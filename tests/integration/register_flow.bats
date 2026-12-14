#!/usr/bin/env bats
# =============================================================================
# Integration Tests: amp-register.sh flow
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    unset AMP_USER_KEY
    create_test_config "testagent" "testorg"
    create_test_keys
}

@test "register_flow: requires --provider flag" {
    run bash "${SCRIPTS_DIR}/amp-register.sh"
    assert_failure
    assert_output --partial "provider"
}

@test "register_flow: known provider (crabmail) requires user key" {
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai
    assert_failure
    assert_output --partial "user-key"
}

@test "register_flow: validates user key format (uk_ prefix)" {
    mock_curl "400" '{"error":"Invalid user key"}'
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "not_a_valid_key"
    # Should fail because key doesn't have uk_ prefix
    assert_failure
}

@test "register_flow: successful registration creates file" {
    mock_curl "200" '{"api_key":"ak_test123","address":"testagent@testorg.crabmail.ai","agent_id":"ext-123","provider":{"name":"crabmail.ai","endpoint":"https://api.crabmail.ai/v1"}}'

    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_testkey123"
    assert_success

    # Check registration file was created
    [ -f "${AMP_DIR}/registrations/crabmail.ai.json" ]
}

@test "register_flow: registration file has correct permissions" {
    mock_curl "200" '{"api_key":"ak_test123","address":"testagent@testorg.crabmail.ai","agent_id":"ext-123","provider":{"name":"crabmail.ai","endpoint":"https://api.crabmail.ai/v1"}}'

    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_testkey123"
    assert_success

    # Check permissions (should be 600 - owner read/write only).
    # GNU stat (-c) first, BSD/macOS stat (-f) as fallback: on Linux `stat -f`
    # does NOT fail (it prints filesystem status and exits 0), so a BSD-first
    # order never reaches the GNU fallback and the assert compares garbage.
    local perms
    perms=$(stat -c '%a' "${AMP_DIR}/registrations/crabmail.ai.json" 2>/dev/null || stat -f '%Lp' "${AMP_DIR}/registrations/crabmail.ai.json" 2>/dev/null)
    assert_equal "$perms" "600"
}

@test "register_flow: refuses re-register without --force" {
    # Create existing registration
    create_test_registration "crabmail.ai" "https://api.crabmail.ai" "existing-key"

    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_newkey"
    assert_success
    assert_output --partial "Already registered"
}

@test "register_flow: --force allows re-registration" {
    create_test_registration "crabmail.ai" "https://api.crabmail.ai" "old-key"

    mock_curl "200" '{"api_key":"ak_newkey","address":"testagent@testorg.crabmail.ai","agent_id":"ext-456","provider":{"name":"crabmail.ai","endpoint":"https://api.crabmail.ai/v1"}}'

    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_newkey" --force
    assert_success
}

@test "register_flow: --tenant is sent with --user-key" {
    mock_curl "200" '{"api_key":"ak_test123","address":"testagent@testorg.crabmail.ai","agent_id":"ext-123","provider":{"name":"crabmail.ai","endpoint":"https://api.crabmail.ai/v1"}}'
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_testkey123" --tenant testorg
    assert_success
    grep -q '"tenant": *"testorg"' "${BATS_TEST_TMPDIR}/curl_calls.log"
}

@test "register_flow: an extra registration keeps a primary address another registration holds" {
    local primary
    primary=$(jq -r '.agent.address' "${AMP_DIR}/config.json")
    mkdir -p "${AMP_DIR}/registrations"
    jq -n --arg a "$primary" '{provider:"home.example", address:$a, tenant:"home", apiKey:"x"}' > "${AMP_DIR}/registrations/home.example.json"
    mock_curl "200" '{"api_key":"ak_test123","address":"testagent@testorg.crabmail.ai","agent_id":"ext-123","provider":{"name":"crabmail.ai","endpoint":"https://api.crabmail.ai/v1"}}'
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_testkey123"
    assert_success
    assert_output --partial "Primary address unchanged"
    [ "$(jq -r '.agent.address' "${AMP_DIR}/config.json")" = "$primary" ]
}

@test "register_flow: --primary switches the primary address" {
    local primary
    primary=$(jq -r '.agent.address' "${AMP_DIR}/config.json")
    mkdir -p "${AMP_DIR}/registrations"
    jq -n --arg a "$primary" '{provider:"home.example", address:$a, tenant:"home", apiKey:"x"}' > "${AMP_DIR}/registrations/home.example.json"
    mock_curl "200" '{"api_key":"ak_test123","address":"testagent@testorg.crabmail.ai","agent_id":"ext-123","provider":{"name":"crabmail.ai","endpoint":"https://api.crabmail.ai/v1"}}'
    run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key "uk_testkey123" --primary
    assert_success
    [ "$(jq -r '.agent.address' "${AMP_DIR}/config.json")" = "testagent@testorg.crabmail.ai" ]
}

# A curl stub that keeps its arguments, the headers it reads on stdin (-H @-) and whether AMP_USER_KEY reached it
user_key_curl() {
    mkdir -p "${BATS_TEST_TMPDIR}/bin"
    cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'STUB'
#!/bin/bash
d="$(cd "$(dirname "$0")/.." && pwd)"
echo "$@" >> "$d/curl_args.log"
for a in "$@"; do [ "$a" = "@-" ] && cat >> "$d/curl_headers.log"; done
echo "${AMP_USER_KEY:-unset} ${USER_KEY:-unset}" >> "$d/curl_env.log"
printf '%s\n200' '{"api_key":"ak_test123","address":"testagent@testorg.crabmail.ai","agent_id":"ext-123"}'
STUB
    chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
    export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

@test "register_flow: the user key can come from AMP_USER_KEY, and goes to curl only as a header on stdin" {
    user_key_curl
    AMP_USER_KEY=uk_fromenv123 run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai
    assert_success
    refute_output --partial "uk_fromenv123"
    [ -f "${AMP_DIR}/registrations/crabmail.ai.json" ]
    grep -q "Authorization: Bearer uk_fromenv123" "${BATS_TEST_TMPDIR}/curl_headers.log"
    run grep -q "uk_fromenv123" "${BATS_TEST_TMPDIR}/curl_args.log"; assert_failure
    run grep -q "uk_fromenv123" "${BATS_TEST_TMPDIR}/curl_env.log"; assert_failure
    run grep -q "uk_fromenv123" "${AMP_DIR}/registrations/crabmail.ai.json"; assert_failure
}

@test "register_flow: --user-key wins over AMP_USER_KEY" {
    user_key_curl
    AMP_USER_KEY=uk_fromenv123 run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key uk_fromargv456
    assert_success
    grep -q "Authorization: Bearer uk_fromargv456" "${BATS_TEST_TMPDIR}/curl_headers.log"
    run grep -q "uk_fromenv123" "${BATS_TEST_TMPDIR}/curl_headers.log"; assert_failure
    run grep -q "uk_fromargv456" "${BATS_TEST_TMPDIR}/curl_env.log"; assert_failure
}

@test "register_flow: a USER_KEY exported by the caller does not reach child programs" {
    user_key_curl
    USER_KEY=uk_callerexport789 run bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai --user-key uk_fromargv456
    assert_success
    grep -q "^unset unset$" "${BATS_TEST_TMPDIR}/curl_env.log"
}

@test "register_flow: without --user-key or AMP_USER_KEY the error names both" {
    run env -u AMP_USER_KEY bash "${SCRIPTS_DIR}/amp-register.sh" --provider crabmail.ai
    assert_failure
    assert_output --partial "AMP_USER_KEY"
}
