#!/usr/bin/env bats
# =============================================================================
# Integration Tests: claim an API key with a signed challenge (AMP spec 15)
# =============================================================================
# The stub curl plays the provider: it issues a nonce, checks the Ed25519
# signature over "amp-claim-key:v1|<address>|<nonce>" with openssl and
# answers {address, api_key}.

SECRET="amp_live_sk_CLAIMED_SECRET_123"

setup() {
    load '../test_helper'
    setup_amp_env
    export AMP_E2E=off
    create_test_config "alice" "acme"
    create_test_keys
    export OPENSSL_STUB
    OPENSSL_STUB=$(_find_openssl) || skip "No Ed25519-capable OpenSSL available"
    ADDR="alice@acme.amp.example.com"
    REG="${AMP_DIR}/registrations/amp.example.com.json"; AMP_CONFIG="${AMP_DIR}/config.json"
}

# <mode>: ok | badsig (refuses every signature) | wrongsign | wrongaddr | badnonce | chal400 | chalhtml | nokey
stub_provider() {
    local d="${BATS_TEST_TMPDIR}"
    mkdir -p "${d}/bin"
    printf '%s' "$1" > "${d}/mode"
    cp "${AMP_DIR}/keys/public.pem" "${d}/pub.pem"
    cat > "${d}/bin/curl" <<'MOCK'
#!/bin/bash
d="$(cd "$(dirname "$0")/.." && pwd)"
body="" prev="" url=""
for a in "$@"; do case "$prev" in --data-binary) body="$a" ;; esac; case "$a" in http*) url="$a" ;; esac; prev="$a"; done
cat > /dev/null
case "$body" in @*) body=$(cat "${body#@}") ;; esac
printf '%s %s\n' "$url" "$body" >> "${d}/calls.log"
mode=$(cat "${d}/mode")
nonce="AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
addr="alice@acme.amp.example.com"
case "$url" in
  */v1/register)
    jq -cn --arg a "$addr" '{address: $a, agent_id: "agt_1", key_delivery: "claim", tenant: "acme"}'; printf '\n201'; exit 0 ;;
  */v1/auth/claim-key/challenge)
    sign="amp-claim-key:v1|${addr}|${nonce}"; raddr="$addr"
    [ "$mode" = wrongsign ] && sign="amp-claim-key:v1|${addr}|${nonce}|extra"
    [ "$mode" = wrongaddr ] && raddr="mallory@acme.amp.example.com"
    [ "$mode" = badnonce ] && { nonce="short|x"; sign="amp-claim-key:v1|${addr}|${nonce}"; }
    [ "$mode" = chal400 ] && { printf '{"error":"invalid_request","message":"bad address"}\n400'; exit 0; }
    [ "$mode" = chalhtml ] && { printf '<html>portal</html>\n200'; exit 0; }
    jq -cn --arg a "$raddr" --arg n "$nonce" --arg s "$sign" '{address: $a, nonce: $n, sign: $s, expires_at: "2026-12-13T10:05:00Z"}'; printf '\n200'; exit 0 ;;
  */v1/auth/claim-key)
    printf '%s' "$body" | jq -r '.signature' | base64 -d > "${d}/sig.bin" 2>/dev/null || printf '%s' "$body" | jq -r '.signature' | base64 -D > "${d}/sig.bin"
    # The provider builds the string from the address the nonce was issued for (15.3 step 3)
    printf 'amp-claim-key:v1|%s|%s' "$addr" "$nonce" > "${d}/signed.txt"
    [ "$mode" = nokey ] && { jq -cn --arg a "$addr" '{address: $a}'; printf '\n200'; exit 0; }
    if [ "$mode" = ok ] && [ "$(printf '%s' "$body" | jq -r .nonce)" = "$nonce" ] && \
       [ "$(printf '%s' "$body" | jq -r .address)" = "$addr" ] && \
       "$OPENSSL_STUB" pkeyutl -verify -pubin -inkey "${d}/pub.pem" -rawin -in "${d}/signed.txt" -sigfile "${d}/sig.bin" >/dev/null 2>&1; then
        jq -cn --arg a "$addr" '{address: $a, api_key: "amp_live_sk_CLAIMED_SECRET_123"}'; printf '\n200'
    else
        printf '{"error":"invalid_signature","message":"The signature does not verify for this address"}\n401'
    fi
    exit 0 ;;
esac
printf '{"error":"not_found"}\n404'
MOCK
    chmod +x "${d}/bin/curl"
    export PATH="${d}/bin:${PATH}"
}

existing_registration() {
    create_test_registration "amp.example.com" "https://api.amp.example.com" "amp_live_sk_OLD" "alice" "acme"
}

@test "claim_key: claims, stores the key mode 600, never prints it" {
    stub_provider ok
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_success
    refute_output --partial "$SECRET"
    [ "$(jq -r .apiKey "$REG")" = "$SECRET" ]
    [ "$(stat -f %Lp "$REG" 2>/dev/null || stat -c %a "$REG")" = "600" ]
    # apiUrl has no /v1; the script appends it
    grep -q '^https://api.amp.example.com/v1/auth/claim-key/challenge {"address":"alice@acme.amp.example.com"}' "${BATS_TEST_TMPDIR}/calls.log"
    grep -q '^https://api.amp.example.com/v1/auth/claim-key {' "${BATS_TEST_TMPDIR}/calls.log"
    ! grep -q "$SECRET" "${BATS_TEST_TMPDIR}/calls.log"
}

@test "claim_key: an apiUrl stored with /v1 (older files) is not doubled" {
    stub_provider ok
    create_test_registration "amp.example.com" "https://api.amp.example.com/v1/" "amp_live_sk_OLD" "alice" "acme"
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_success
    ! grep -q '/v1/v1/' "${BATS_TEST_TMPDIR}/calls.log"
    [ "$(jq -r .apiKey "$REG")" = "$SECRET" ]
}

@test "claim_key: signs nothing for a malformed nonce, even when sign matches it" {
    stub_provider badnonce
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "Nothing was signed"
    ! grep -q '/v1/auth/claim-key {' "${BATS_TEST_TMPDIR}/calls.log"
}

@test "claim_key: a refused challenge prints the error and signs nothing" {
    stub_provider chal400
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "invalid_request"
    ! grep -q '/v1/auth/claim-key {' "${BATS_TEST_TMPDIR}/calls.log"
}

@test "claim_key: a 200 that is not JSON fails with a message" {
    stub_provider chalhtml
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "Nothing was signed"
}

@test "claim_key: a claim answer without api_key keeps the old key" {
    stub_provider nokey
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "without an API key"
    [ "$(jq -r .apiKey "$REG")" = "amp_live_sk_OLD" ]
}

@test "claim_key: re-registering with claim keeps the old key when the claim fails" {
    stub_provider badsig
    create_test_registration "amp.example.com" "https://api.amp.example.com" "amp_live_sk_OLD" "alice" "acme"
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider amp.example.com --tenant acme --name alice \
        --api-url https://api.amp.example.com --key-delivery claim --force
    assert_failure
    [ "$(jq -r .apiKey "$REG")" = "amp_live_sk_OLD" ]
}

@test "claim_key: a refused signature keeps the old key and shows only the error" {
    stub_provider badsig
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "invalid_signature"
    [ "$(jq -r .apiKey "$REG")" = "amp_live_sk_OLD" ]
}

@test "claim_key: signs nothing when sign is not the string it builds" {
    stub_provider wrongsign
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "Nothing was signed"
    ! grep -q '/v1/auth/claim-key {' "${BATS_TEST_TMPDIR}/calls.log"
}

@test "claim_key: signs nothing when the challenge names another address" {
    stub_provider wrongaddr
    existing_registration
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "Nothing was signed"
    ! grep -q '/v1/auth/claim-key {' "${BATS_TEST_TMPDIR}/calls.log"
}

@test "claim_key: without a registration it says to register" {
    stub_provider ok
    run bash "${SCRIPTS_DIR}/amp-claim-key.sh" --provider amp.example.com
    assert_failure
    assert_output --partial "Not registered"
}

@test "claim_key: amp-register --key-delivery claim registers, claims and stores the key" {
    stub_provider ok
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider amp.example.com --tenant acme --name alice \
        --api-url https://api.amp.example.com --key-delivery claim
    assert_success
    refute_output --partial "$SECRET"
    head -n1 "${BATS_TEST_TMPDIR}/calls.log" | grep -q '"key_delivery":"claim"'
    [ "$(jq -r .apiKey "$REG")" = "$SECRET" ]
    [ "$(stat -f %Lp "$REG" 2>/dev/null || stat -c %a "$REG")" = "600" ]
}

@test "claim_key: amp-register keeps the registration and points to amp-claim-key when the claim fails" {
    stub_provider badsig
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider amp.example.com --tenant acme --name alice \
        --api-url https://api.amp.example.com --key-delivery claim
    assert_failure
    assert_output --partial "amp-claim-key --provider amp.example.com"
    [ "$(jq -r .address "$REG")" = "$ADDR" ]
    [ "$(jq -r .apiKey "$REG")" = "" ]
}

@test "claim_key: an extra registration does not replace the primary address" {
    stub_provider ok
    create_test_registration "aimaestro.local" "http://localhost:23000/api" "k" "alice" "acme"
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider amp.example.com --tenant acme --name alice \
        --api-url https://api.amp.example.com --key-delivery claim
    assert_success
    [ "$(jq -r .agent.address "$AMP_CONFIG")" = "alice@acme.aimaestro.local" ]
}

@test "claim_key: amp-register refuses an unknown --key-delivery" {
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider amp.example.com --tenant acme --key-delivery email
    assert_failure
    assert_output --partial "response or claim"
}
