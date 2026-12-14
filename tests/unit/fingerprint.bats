#!/usr/bin/env bats
# =============================================================================
# Tests: an identity-key fingerprint is SHA256: + base64(SHA-256(raw 32-byte key))
# (AMP 15.3, 14.4). It used to be the SHA-256 of the whole DER SPKI.
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config "fpagent" "testorg"
    source_amp_helper
    [ -n "$OPENSSL_BIN" ] || skip "No Ed25519-capable OpenSSL available"
}

# SHA256: + base64(SHA-256) of the last 32 bytes of the key's DER, the raw key, computed apart from the helper
raw_fp() {
    echo "SHA256:$("$OPENSSL_BIN" pkey -pubin -in "$1" -outform DER | tail -c 32 | "$OPENSSL_BIN" dgst -sha256 -binary | base64 | tr -d '\n')"
}

@test "the RFC 8032 test 1 key has the fingerprint the spec defines" {
    # MCow... is the SPKI of raw key d75a9801...511a (AMP 15.3 example)
    printf -- '-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=\n-----END PUBLIC KEY-----\n' > "${BATS_TEST_TMPDIR}/k.pem"
    want="SHA256:$(printf 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a' | xxd -r -p | "$OPENSSL_BIN" dgst -sha256 -binary | base64)"
    [ "$want" = "SHA256:If4x36FUomFia/hUBG/SJxt77UtqvkWqWId+9H+XIbk=" ]
    run amp_register_fingerprint "${BATS_TEST_TMPDIR}/k.pem"
    assert_output "$want"
    run amp_ed25519_fingerprint "${BATS_TEST_TMPDIR}/k.pem"
    assert_output "$want"
}

@test "generate_keypair prints the fingerprint of the raw key" {
    run generate_keypair
    assert_success
    assert_output "$(raw_fp "${AMP_KEYS_DIR}/public.pem")"
    [[ "$output" =~ ^SHA256:[A-Za-z0-9+/]{43}=$ ]]
}

@test "generate_keypair_to prints the fingerprint of the raw key" {
    run generate_keypair_to "${BATS_TEST_TMPDIR}/rot"
    assert_success
    assert_output "$(raw_fp "${BATS_TEST_TMPDIR}/rot/public.pem")"
}

@test "keypair_fingerprint of an existing key is the raw-key fingerprint" {
    create_test_keys
    run keypair_fingerprint "${AMP_KEYS_DIR}/private.pem"
    assert_success
    assert_output "$(raw_fp "${AMP_KEYS_DIR}/public.pem")"
}

@test "a config written with the old SPKI fingerprint still shows the raw-key one" {
    create_test_keys
    old="SHA256:$("$OPENSSL_BIN" pkey -pubin -in "${AMP_KEYS_DIR}/public.pem" -outform DER | "$OPENSSL_BIN" dgst -sha256 -binary | base64)"
    jq --arg fp "$old" '.agent.fingerprint = $fp' "$AMP_CONFIG" > "${AMP_CONFIG}.t" && mv "${AMP_CONFIG}.t" "$AMP_CONFIG"
    load_config
    [ "$AMP_FINGERPRINT" = "$(raw_fp "${AMP_KEYS_DIR}/public.pem")" ]
    [ "$AMP_FINGERPRINT" != "$old" ]
    run get_identity
    [ "$(printf '%s' "$output" | jq -r '.fingerprint')" = "$AMP_FINGERPRINT" ]
}

@test "without a key file the stored fingerprint is kept" {
    run amp_own_fingerprint
    assert_output "SHA256:testfingerprint123"
}
