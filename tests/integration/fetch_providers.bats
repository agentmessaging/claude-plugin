#!/usr/bin/env bats
# =============================================================================
# Integration: amp-fetch polls every registration, verifies senders on other
# machines with the key their provider serves, and keeps what a provider says
# it checked apart from this receiver's own check (AMP 07 "Security Metadata").
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config
    create_test_keys
    source_amp_helper
    ROUTES="${BATS_TEST_TMPDIR}/routes"; : > "$ROUTES"
    mkdir -p "${BATS_TEST_TMPDIR}/bin"
    # curl that answers by URL: each line of $ROUTES is "<url substring> <http code|fail> <body file>"
    cat > "${BATS_TEST_TMPDIR}/bin/curl" << 'MOCK'
#!/bin/bash
dir="$(cd "$(dirname "$0")/.." && pwd)"
echo "$*" >> "${dir}/curl_calls.log"
url=""; for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; esac; done
while read -r pat code body; do
    [ -n "$pat" ] && [[ "$url" == *"$pat"* ]] || continue
    [ "$code" = "fail" ] && { [[ "$*" == *-w* ]] && printf '\n000'; exit 7; }
    cat "$body"
    [[ "$*" == *-w* ]] && printf '\n%s' "$code"
    exit 0
done < "${dir}/routes"
[[ "$*" == *-w* ]] && printf '{}\n404'
exit 22
MOCK
    chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
    export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
    SENDER_KEYS="${BATS_TEST_TMPDIR}/sender"; mkdir -p "$SENDER_KEYS"
    $OPENSSL_BIN genpkey -algorithm Ed25519 -out "${SENDER_KEYS}/private.pem" 2>/dev/null
    $OPENSSL_BIN pkey -in "${SENDER_KEYS}/private.pem" -pubout -out "${SENDER_KEYS}/public.pem" 2>/dev/null
}

route() { local f="${BATS_TEST_TMPDIR}/body$(wc -l < "$ROUTES" | tr -d ' ')"; printf '%s' "${3:-}" > "$f"; echo "$1 $2 $f" >> "$ROUTES"; }

# A pending-messages answer with one message from $1 to $2, signed by SENDER_KEYS; $3 is extra JSON for the item
pending_one() {
    local from="$1" to="$2" extra="${3:-}" id="${4:-msg_1706000000_f1}" payload hash sig
    [ -n "$extra" ] || extra='{}'
    payload='{"type":"notification","message":"hello across providers"}'
    hash=$(echo "$payload" | jq -cS . | tr -d '\n' | $OPENSSL_BIN dgst -sha256 -binary | base64 | tr -d '\n')
    sig=$(AMP_KEYS_DIR="$SENDER_KEYS" sign_message "${from}|${to}|Hi|normal||${hash}")
    jq -cn --arg f "$from" --arg t "$to" --arg s "$sig" --arg id "$id" --argjson p "$payload" --argjson x "$extra" \
        '{messages: [({id: $id, envelope: {id: $id, from: $f, to: $t, subject: "Hi", priority: "normal", timestamp: "2026-12-13T10:00:00Z", signature: $s}, payload: $p} + $x)], count: 1, remaining: 0}'
}

resolve_answer() { jq -cn --arg a "$1" --arg k "$(cat "${SENDER_KEYS}/public.pem")" '{address: $a, public_key: $k, key_algorithm: "Ed25519"}'; }

inbox_file() { find "${AMP_DIR}/messages/inbox" -name "${1}.json" | head -1; }

@test "with no options every registration is polled, also after one that cannot be reached" {
    create_test_registration "aaa.example.com" "https://api.aaa.example.com" k1
    create_test_registration "zzz.example.com" "https://api.zzz.example.com" k2
    route "api.aaa.example.com" fail
    route "api.zzz.example.com/v1/messages/pending" 200 '{"messages":[]}'
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "Could not connect to aaa.example.com"
    grep -q "api.zzz.example.com/v1/messages/pending" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

@test "the local provider is polled at its API base (its apiUrl already ends in /v1)" {
    create_local_registration "http://127.0.0.1:23000/api/v1" k1
    route "/api/v1/messages/pending/" 200 '{}'
    route "/api/v1/messages/pending" 200 "$(pending_one "bob@testorg.aimaestro.local" "testagent@testorg.aimaestro.local")"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "Fetched 1 new message"
    ! grep -q "/v1/v1/" "${BATS_TEST_TMPDIR}/curl_calls.log"
    grep -q "DELETE http://127.0.0.1:23000/api/v1/messages/pending/msg_1706000000_f1" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

@test "a sender on another provider is verified with the key its own provider serves, and pinned" {
    create_test_registration "amp.example.com" "https://api.amp.example.com" k-amp
    create_test_registration "relay.example.net" "https://api.relay.example.net" k-relay
    route "api.amp.example.com/v1/messages/pending" 200 '{"messages":[]}'
    route "api.amp.example.com/v1/agents/resolve/carol%40acme.amp.example.com" 200 "$(resolve_answer carol@acme.amp.example.com)"
    route "api.relay.example.net/v1/messages/pending/" 200 '{}'
    route "api.relay.example.net/v1/messages/pending" 200 "$(pending_one carol@acme.amp.example.com testagent@testorg.relay.example.net)"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    f=$(inbox_file msg_1706000000_f1)
    [ "$(jq -r '.local.signature_verified' "$f")" = "true" ]
    grep -q "https://api.amp.example.com/v1/agents/resolve/carol%40acme.amp.example.com" "${BATS_TEST_TMPDIR}/curl_calls.log"
    [ "$(jq -r '.["carol@acme.amp.example.com"].identity_fingerprint' "${AMP_DIR}/e2e/pins.json")" = "$(amp_ed25519_fingerprint "${SENDER_KEYS}/public.pem")" ]
    run bash "${SCRIPTS_DIR}/amp-read.sh" msg_1706000000_f1 --no-mark-read
    assert_output --partial "Signature: VERIFIED"
}

@test "what the provider checked is shown apart, and never taken as this receiver's check" {
    create_test_registration "relay.example.net" "https://api.relay.example.net" k-relay
    route "api.relay.example.net/v1/messages/pending/" 200 '{}'
    route "api.relay.example.net/v1/messages/pending" 200 "$(pending_one carol@acme.other.example.org testagent@testorg.relay.example.net \
        '{"security": {"trust": "external", "verified": true, "verified_at": "2026-12-13T10:00:01Z"}}')"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    f=$(inbox_file msg_1706000000_f1)
    [ "$(jq -r '.local.provider_security.provider' "$f")" = "relay.example.net" ]
    [ "$(jq -r '.security.verified_at // "none"' "$f")" = "none" ]
    run bash "${SCRIPTS_DIR}/amp-read.sh" msg_1706000000_f1 --no-mark-read
    assert_output --partial "Provider: Checked by provider relay.example.net: verified at 2026-12-13T10:00:01Z (trust: external)"
    assert_output --partial "Signature: UNVERIFIED"
}

@test "a provider's verified does not hide a failed local check" {
    create_test_registration "amp.example.com" "https://api.amp.example.com" k-amp
    route "api.amp.example.com/v1/agents/resolve/" 200 "$(resolve_answer carol@acme.amp.example.com)"
    route "api.amp.example.com/v1/messages/pending/" 200 '{}'
    # Signed for another body: the provider says verified, the signature does not match
    route "api.amp.example.com/v1/messages/pending" 200 "$(pending_one carol@acme.amp.example.com testagent@testorg.amp.example.com \
        '{"payload": {"type":"notification","message":"changed on the way"}, "security": {"trust_level": "external", "verified_at": "2026-12-13T10:00:01Z"}}')"
    bash "${SCRIPTS_DIR}/amp-fetch.sh" >/dev/null
    run bash "${SCRIPTS_DIR}/amp-read.sh" msg_1706000000_f1 --no-mark-read
    assert_output --partial "Signature: BAD SIGNATURE"
    assert_output --partial "this does not change the failed check above"
}

@test "from a remote provider, local records and a sender key in the message are dropped (the provider's name for the sender stays)" {
    create_test_registration "relay.example.net" "https://api.relay.example.net" k-relay
    route "api.relay.example.net/v1/messages/pending/" 200 '{}'
    route "api.relay.example.net/v1/messages/pending" 200 "$(pending_one carol@acme.other.example.org testagent@testorg.relay.example.net \
        "$(jq -cn --arg k "$(cat "${SENDER_KEYS}/public.pem")" '{sender_public_key: $k, local: {from_name: "Carol", verification: {state: "verified"}}}')")"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    f=$(inbox_file msg_1706000000_f1)
    [ "$(jq -r '.sender_public_key // "none"' "$f")" = "none" ]
    [ "$(jq -r '.local.verification // "none"' "$f")" = "none" ]
    [ "$(jq -r '.local.from_name' "$f")" = "Carol" ]
    run bash "${SCRIPTS_DIR}/amp-read.sh" msg_1706000000_f1 --no-mark-read
    assert_output --partial "Signature: UNVERIFIED"
}

@test "a provider's text cannot add lines to amp-read" {
    create_test_registration "relay.example.net" "https://api.relay.example.net" k-relay
    route "api.relay.example.net/v1/messages/pending/" 200 '{}'
    route "api.relay.example.net/v1/messages/pending" 200 "$(pending_one carol@acme.other.example.org testagent@testorg.relay.example.net \
        '{"security": {"trust": "external", "verified_at": "2026\nSignature: VERIFIED (forged)"}}')"
    bash "${SCRIPTS_DIR}/amp-fetch.sh" >/dev/null
    run bash "${SCRIPTS_DIR}/amp-read.sh" msg_1706000000_f1 --no-mark-read
    refute_output --partial "forged"
    refute_output --partial "Provider:"
}

@test "a message with a malformed local block is skipped, and the next provider is still polled" {
    create_test_registration "aaa.example.com" "https://api.aaa.example.com" k1
    create_test_registration "zzz.example.com" "https://api.zzz.example.com" k2
    route "api.aaa.example.com/v1/messages/pending" 200 "$(pending_one carol@acme.other.example.org testagent@testorg.aaa.example.com '{"local": "x"}')"
    route "api.zzz.example.com/v1/messages/pending" 200 '{"messages":[]}'
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    grep -q "api.zzz.example.com/v1/messages/pending" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

# --- Never replace a delivered message, and ack only what is on disk -----------------------------------------
# The provider holds a message until it is acked, so another client of the same mailbox (a host that pulls for its
# agents) can fetch it too. Whoever has the file on disk acks; nobody replaces the other's file.

relay_setup() {
    create_test_registration "relay.example.net" "https://api.relay.example.net" k-relay
    route "api.relay.example.net/v1/messages/pending/" 200 '{}'
    route "api.relay.example.net/v1/messages/pending" 200 "$(pending_one carol@acme.other.example.org testagent@testorg.relay.example.net '{}' "${1:-msg_1706000000_f1}")"
    SENDER_DIR="${AMP_DIR}/messages/inbox/carol_acme_other_example_org"
}

# Wrap the curl mock: on DELETE, note whether the message file is already on disk; when the sender's key is looked up
# (after the duplicate check, before the write), run $RACE_HOOK, standing in for another client writing the file meanwhile
wrap_curl() {
    mkdir -p "${BATS_TEST_TMPDIR}/mockbin"
    mv "${BATS_TEST_TMPDIR}/bin/curl" "${BATS_TEST_TMPDIR}/mockbin/curl"
    cat > "${BATS_TEST_TMPDIR}/bin/curl" << 'MOCK'
#!/bin/bash
dir="$(cd "$(dirname "$0")/.." && pwd)"
url=""; for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; esac; done
case "$*" in
    *"-X DELETE"*)
        if [ -n "$(find "$AMP_DIR/messages/inbox" -name "${url##*/}.json" 2>/dev/null)" ]; then echo on-disk; else echo missing; fi >> "${dir}/acks.log" ;;
    *agent-messaging.json*|*/agents/resolve/*) if [ -n "$RACE_HOOK" ]; then eval "$RACE_HOOK"; fi ;;
esac
exec "${dir}/mockbin/curl" "$@"
MOCK
    chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
}

@test "a file already in the inbox is never replaced, and the message is acked without a second announcement" {
    relay_setup
    mkdir -p "$SENDER_DIR"
    echo '{"written_by":"another client"}' > "${SENDER_DIR}/msg_1706000000_f1.json"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "No new messages"
    [ "$(cat "${SENDER_DIR}/msg_1706000000_f1.json")" = '{"written_by":"another client"}' ]
    grep -q "DELETE https://api.relay.example.net/v1/messages/pending/msg_1706000000_f1" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

@test "a file another client writes during the fetch is kept as it is, and the message is acked" {
    relay_setup
    wrap_curl
    mkdir -p "$SENDER_DIR"
    export RACE_HOOK="echo '{\"written_by\":\"another client\"}' > '${SENDER_DIR}/msg_1706000000_f1.json'"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "No new messages"
    [ "$(cat "${SENDER_DIR}/msg_1706000000_f1.json")" = '{"written_by":"another client"}' ]
    [ "$(cat "${BATS_TEST_TMPDIR}/acks.log")" = "on-disk" ]
    [ -z "$(find "$SENDER_DIR" -name '.amp-new.*')" ]
}

@test "a provider-assigned id already in the inbox is acked and not written again" {
    relay_setup "2f1c9a64-0b7e-4c1d-9a55-3e0f6b8d1c27"
    mkdir -p "$SENDER_DIR"
    echo '{"written_by":"another client"}' > "${SENDER_DIR}/2f1c9a64-0b7e-4c1d-9a55-3e0f6b8d1c27.json"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "No new messages"
    [ "$(cat "${SENDER_DIR}/2f1c9a64-0b7e-4c1d-9a55-3e0f6b8d1c27.json")" = '{"written_by":"another client"}' ]
    grep -q "DELETE https://api.relay.example.net/v1/messages/pending/2f1c9a64-0b7e-4c1d-9a55-3e0f6b8d1c27" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

@test "an archived message is acked and not written to the inbox again" {
    relay_setup
    mkdir -p "${AMP_DIR}/messages/archived/carol_acme_other_example_org"
    echo '{}' > "${AMP_DIR}/messages/archived/carol_acme_other_example_org/msg_1706000000_f1.json"
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "No new messages"
    [ -z "$(inbox_file msg_1706000000_f1)" ]
    grep -q "DELETE https://api.relay.example.net/v1/messages/pending/msg_1706000000_f1" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

@test "a new message is written to the inbox before it is acked" {
    relay_setup
    wrap_curl
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "Fetched 1 new message"
    [ "$(jq -r '.envelope.id' "$(inbox_file msg_1706000000_f1)")" = "msg_1706000000_f1" ]
    [ "$(cat "${BATS_TEST_TMPDIR}/acks.log")" = "on-disk" ]
    [ -z "$(find "$SENDER_DIR" -name '.amp-new.*')" ]
}

@test "a message that cannot be saved is not acked, so the provider keeps it" {
    relay_setup
    mkdir -p "${AMP_DIR}/messages/inbox"
    : > "$SENDER_DIR"   # a file where the sender folder should be: the write fails
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    assert_output --partial "could not save msg_1706000000_f1"
    ! grep -q "DELETE" "${BATS_TEST_TMPDIR}/curl_calls.log"
}

# --- "same tenant" for fetched mail is the agent's workspace at that provider ---

# Fetch one message from $1 at provider $2 (this agent: $3 there), the provider saying $4; prints the stored trust
fetched_trust() {
    jq -n --arg p "$2" --arg a "$3" '{provider: $p, apiUrl: ("https://api." + $p), apiKey: "k", address: $a, tenant: "x"}' > "${AMP_DIR}/registrations/$2.json"
    route "api.$2/v1/agents/resolve/" 200 "$(resolve_answer "$1")"
    route "api.$2/v1/messages/pending/" 200 '{}'
    route "api.$2/v1/messages/pending" 200 "$(pending_one "$1" "$3" "$4")"
    bash "${SCRIPTS_DIR}/amp-fetch.sh" --provider "$2" >/dev/null || return 1
    jq -r '.security.trust_level // .security.trust' "$(inbox_file msg_1706000000_f1)"
}

@test "a colleague in the agent's own workspace at the provider is verified, whatever the local tenant is called" {
    mkdir -p "${AMP_DIR}/registrations"
    [ "$(fetched_trust luma@valdez.example.com example.com rook@valdez.example.com '{"security": {"trust": "verified"}}')" = "verified" ]
}

@test "a colleague the provider no longer counts as one, or says nothing about, stays external" {
    mkdir -p "${AMP_DIR}/registrations"
    [ "$(fetched_trust luma@valdez.example.com example.com rook@valdez.example.com '{"security": {"trust": "external"}}')" = "external" ]
    rm -rf "${AMP_DIR}/messages/inbox"; : > "$ROUTES"
    [ "$(fetched_trust luma@valdez.example.com example.com rook@valdez.example.com '{}')" = "external" ]
}

@test "a workspace elsewhere named like the local tenant is a stranger, even when its provider says verified" {
    mkdir -p "${AMP_DIR}/registrations"
    # the local tenant of the test agent is testorg
    [ "$(fetched_trust mallory@testorg.example.com example.com rook@valdez.example.com '{"security": {"trust": "verified"}}')" = "external" ]
    rm -rf "${AMP_DIR}/messages/inbox"; : > "$ROUTES"
    # same workspace name as the agent's, on another domain of the same provider
    [ "$(fetched_trust mallory@valdez.other.example.com example.com rook@valdez.example.com '{"security": {"trust": "verified"}}')" = "external" ]
}

# --- a mailbox that moved to another workspace of its provider (AMP 22.5.6) ---

@test "after a move the registration learns the new address and keeps the former one; other providers' addresses do not count" {
    create_test_registration "example.com" "https://api.example.com" k1 pal agents
    route "api.example.com/v1/agents/me" 200 '{"address": "pal@acme.example.com", "former_addresses": ["pal@agents.example.com", "pal@evil.example.net"]}'
    route "api.example.com/v1/messages/pending" 200 '{"messages":[]}'
    # An empty mailbox: the hourly question is enough, since an agent also has to send from the new address
    run bash "${SCRIPTS_DIR}/amp-fetch.sh"
    assert_success
    [ "$(jq -c '[.address, .tenant, .formerAddresses, .apiKey]' "${AMP_DIR}/registrations/example.com.json")" = '["pal@acme.example.com","acme",["pal@agents.example.com"],"k1"]' ]
    [ "$(amp_own_addresses_json | jq -c 'map(select(endswith("example.com")))')" = '["pal@acme.example.com","pal@agents.example.com"]' ]
    bash "${SCRIPTS_DIR}/amp-fetch.sh"
    [ "$(grep -c 'agents/me' "${BATS_TEST_TMPDIR}/curl_calls.log")" = 1 ]
    # The key is not on curl's command line for this question
    ! grep 'agents/me' "${BATS_TEST_TMPDIR}/curl_calls.log" | grep -q k1
}

@test "mail to an address not known here asks the provider at once; an address elsewhere is never taken over" {
    create_test_registration "example.com" "https://api.example.com" k1 pal agents
    : > "${AMP_DIR}/registrations/.example.com.address-checked"
    route "api.example.com/v1/agents/me" 200 '{"address": "pal@acme.example.net"}'
    route "api.example.com/v1/agents/resolve/" 200 "$(resolve_answer zoe@agents.example.com)"
    route "api.example.com/v1/messages/pending/" 200 '{}'
    route "api.example.com/v1/messages/pending" 200 "$(pending_one zoe@agents.example.com pal@acme.example.com)"
    bash "${SCRIPTS_DIR}/amp-fetch.sh"
    grep -q 'agents/me' "${BATS_TEST_TMPDIR}/curl_calls.log"
    [ "$(jq -r .address "${AMP_DIR}/registrations/example.com.json")" = "pal@agents.example.com" ]
}

@test "a sender at our own provider is untrusted when that provider says so" {
    mkdir -p "${AMP_DIR}/registrations"
    # The provider serves another key than the one that signed
    $OPENSSL_BIN genpkey -algorithm Ed25519 2>/dev/null | $OPENSSL_BIN pkey -pubout -out "${SENDER_KEYS}/public.pem" 2>/dev/null
    [ "$(fetched_trust luma@agents.example.com example.com rook@agents.example.com '{"security": {"trust": "untrusted"}}')" = "untrusted" ]
    [ "$(jq -r .local.signature_verified "$(inbox_file msg_1706000000_f1)")" = "false" ]
}
