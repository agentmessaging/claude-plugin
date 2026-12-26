#!/usr/bin/env bats
# =============================================================================
# Integration Tests: amp-send.sh routing decisions
# Catches PR #15 bug: filesystem delivery only when config.json exists
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config "sender" "testorg"
    create_test_keys

    # Create agents index for address lookup
    mkdir -p "${HOME}/.agent-messaging/agents"
}

# --- PR #15 regression: filesystem check requires config.json ---

@test "send_routing: local delivery requires recipient config.json" {
    # Set up a recipient directory WITHOUT config.json (simulates remote agent)
    local recipient_dir="${HOME}/.agent-messaging/agents/alice"
    mkdir -p "${recipient_dir}/messages/inbox"
    # No config.json — agent exists on another host

    # Create local registration so the script can try API
    create_local_registration "http://localhost:99999/api/v1" "test-api-key"

    # Mock curl to simulate API response
    mock_curl "200" '{"id":"msg_123_abc","status":"sent","method":"api"}'

    # Send to alice — should NOT attempt filesystem delivery
    # because alice's dir has no config.json
    run bash "${SCRIPTS_DIR}/amp-send.sh" "alice" "Test" "Hello alice"
    assert_success
    # Should route via API, not filesystem
    assert_output --partial "AMP routing"
}

@test "send_routing: filesystem delivery when recipient has config.json" {
    # Set up a recipient WITH config.json (local agent)
    local recipient_uuid="test-uuid-alice"
    local recipient_dir="${HOME}/.agent-messaging/agents/${recipient_uuid}"
    mkdir -p "${recipient_dir}/messages/inbox"
    mkdir -p "${recipient_dir}/keys"
    cat > "${recipient_dir}/config.json" << 'EOF'
{
  "version": "1.1",
  "agent": {
    "name": "alice",
    "tenant": "testorg",
    "address": "alice@testorg.aimaestro.local"
  }
}
EOF

    # Create index mapping alice -> UUID
    echo '{"alice":"test-uuid-alice"}' > "${HOME}/.agent-messaging/agents/.index.json"

    # Create local registration
    create_local_registration "http://localhost:99999/api/v1" "test-api-key"

    run bash "${SCRIPTS_DIR}/amp-send.sh" "alice" "Test" "Hello alice"
    assert_success
    # Should deliver via filesystem
    assert_output --partial "local filesystem delivery"
}

@test "send_routing: filesystem delivery creates message in recipient inbox" {
    # Set up local recipient
    local recipient_uuid="test-uuid-bob"
    local recipient_dir="${HOME}/.agent-messaging/agents/${recipient_uuid}"
    mkdir -p "${recipient_dir}/messages/inbox"
    mkdir -p "${recipient_dir}/keys"
    cat > "${recipient_dir}/config.json" << 'EOF'
{
  "version": "1.1",
  "agent": {
    "name": "bob",
    "tenant": "testorg",
    "address": "bob@testorg.aimaestro.local"
  }
}
EOF

    echo '{"bob":"test-uuid-bob"}' > "${HOME}/.agent-messaging/agents/.index.json"
    create_local_registration "http://localhost:99999/api/v1" "test-api-key"

    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob" "Hello" "Hi Bob"
    assert_success

    # Verify message file exists in recipient's inbox
    local inbox_files
    inbox_files=$(find "${recipient_dir}/messages/inbox" -name "msg_*.json" | head -1)
    [ -n "$inbox_files" ]
}

@test "send_routing: no registration and no local recipient fails gracefully" {
    # No registrations, no recipient on filesystem → should fail
    run bash "${SCRIPTS_DIR}/amp-send.sh" "alice" "Test" "Hello"

    # Should report auto-registration failure and no local recipient
    # With no AI Maestro running, auto-reg curl will fail
    assert_output --partial "Cannot deliver"
}

@test "send_routing: external address requires provider registration" {
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@acme.crabmail.ai" "Test" "Hello"
    assert_failure
    assert_output --partial "Not registered with provider"
}

@test "send_routing: external delivery uses registered provider API" {
    create_test_registration "crabmail.ai" "https://api.crabmail.ai" "ext-key-123" "sender" "testorg"

    mock_curl "200" '{"id":"msg_ext_abc","status":"sent"}'

    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@acme.crabmail.ai" "Test" "Hello" 2>&1
    assert_success

    # Verify curl was called with the crabmail API URL
    local calls
    calls=$(get_curl_calls)
    echo "$calls" | grep -q "crabmail.ai"
}

@test "send_routing: external delivery posts the flat /v1/route body, not an envelope" {
    create_test_registration "crabmail.ai" "https://api.crabmail.ai" "ext-key-123" "sender" "testorg"
    mock_curl "200" '{"id":"msg_ext_abc","status":"sent"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@acme.crabmail.ai" "Flat" "Hello" 2>&1
    assert_success
    local calls
    calls=$(get_curl_calls)
    echo "$calls" | grep -q '"to": *"bob@acme.crabmail.ai"'
    echo "$calls" | grep -q '"signature"'
    ! echo "$calls" | grep -q '"envelope"'
}

# --- A recipient on a provider this agent is not registered with goes through its own provider (AMP 01, 06) ---

# registration <provider> <address> with a routeUrl that names the provider, so the curl log shows which was used
home_registration() {
    jq -n --arg p "$1" --arg a "$2" \
        '{provider: $p, apiUrl: ("https://api." + $p), routeUrl: ("https://api." + $p + "/v1/route"), address: $a, tenant: "acme", apiKey: "k"}' \
        > "${AMP_DIR}/registrations/$1.json"
}

@test "send_routing: a foreign recipient goes to the only external registration's /v1/route, flat body" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    create_local_registration "http://localhost:99999/api/v1" "local-key"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" 2>&1
    assert_success
    assert_output --partial "sent via home.example.com"
    local calls
    calls=$(get_curl_calls)
    echo "$calls" | grep -q "https://api.home.example.com/v1/route"
    echo "$calls" | grep -q '"to": *"bob@team.other.net"'
    echo "$calls" | grep -q '"signature"'
    run grep -q '"envelope"\|localhost:99999' "${BATS_TEST_TMPDIR}/curl_calls.log"; assert_failure
    # signed and kept as the home address
    [ "$(jq -r '.envelope.from' "$(find "${AMP_DIR}/messages/sent" -name '*.json' | head -1)")" = "sender@acme.home.example.com" ]
}

@test "send_routing: a registration at the recipient's provider is still preferred" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "other.net" "sender@acme.other.net"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" 2>&1
    assert_success
    get_curl_calls | grep -q "https://api.other.net/v1/route"
    run grep -q "api.home.example.com" "${BATS_TEST_TMPDIR}/curl_calls.log"; assert_failure
}

@test "send_routing: with several external registrations, the one holding the primary address sends" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "second.example.org" "sender@acme.second.example.org"
    jq '.agent.address = "sender@acme.second.example.org"' "${AMP_DIR}/config.json" > "${AMP_DIR}/c.json" && mv "${AMP_DIR}/c.json" "${AMP_DIR}/config.json"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" 2>&1
    assert_success
    get_curl_calls | grep -q "https://api.second.example.org/v1/route"
}

@test "send_routing: several external registrations and none primary is an error that lists them" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "second.example.org" "sender@acme.second.example.org"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello"
    assert_failure
    assert_output --partial "home.example.com (sender@acme.home.example.com)"
    assert_output --partial "second.example.org (sender@acme.second.example.org)"
    assert_output --partial "--provider"
    [ ! -s "${BATS_TEST_TMPDIR}/curl_calls.log" ]
}

@test "send_routing: --provider picks the registration that sends" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "second.example.org" "sender@acme.second.example.org"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --provider second.example.org 2>&1
    assert_success
    get_curl_calls | grep -q "https://api.second.example.org/v1/route"
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --provider nowhere.example
    assert_failure
    assert_output --partial "Not registered with provider 'nowhere.example'"
}

@test "send_routing: a foreign recipient never falls back to the local provider" {
    create_local_registration "http://localhost:99999/api/v1" "local-key"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello"
    assert_failure
    assert_output --partial "Not registered with provider"
    [ ! -s "${BATS_TEST_TMPDIR}/curl_calls.log" ]
}

@test "send_routing: an attachment for a foreign recipient uploads to the sending provider, never the local one" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    create_local_registration "http://localhost:99999/api/v1" "local-key"
    echo "hello" > "${BATS_TEST_TMPDIR}/note.txt"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --attach "${BATS_TEST_TMPDIR}/note.txt" 2>&1
    get_curl_calls | grep -q "api.home.example.com"
    run grep -q "localhost:99999" "${BATS_TEST_TMPDIR}/curl_calls.log"; assert_failure
}

@test "send_routing: a registration file named with the tenant still counts as the recipient's provider" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    jq '.agent.address = "sender@acme.home.example.com"' "${AMP_DIR}/config.json" > "${AMP_DIR}/c.json" && mv "${AMP_DIR}/c.json" "${AMP_DIR}/config.json"
    jq -n '{provider: "other.net", apiUrl: "https://api.other.net", routeUrl: "https://api.other.net/v1/route", address: "sender@acme.other.net", apiKey: "k"}' \
        > "${AMP_DIR}/registrations/acme.other.net.json"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" 2>&1
    assert_success
    get_curl_calls | grep -q "https://api.other.net/v1/route"
}

@test "send_routing: a local registration without a provider field is still never used for a foreign recipient" {
    jq -n '{apiUrl: "http://localhost:99999/api/v1", address: "sender@testorg.aimaestro.local", apiKey: "k"}' \
        > "${AMP_DIR}/registrations/testorg.aimaestro.local.json"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello"
    assert_failure
    assert_output --partial "Not registered with provider"
    [ ! -s "${BATS_TEST_TMPDIR}/curl_calls.log" ]
}

@test "send_routing: --provider is case-insensitive, refuses a path, and lists the registrations when it misses" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "second.example.org" "sender@acme.second.example.org"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --provider SECOND.example.org 2>&1
    assert_success
    assert_output --partial "sent via second.example.org"
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --provider "../x/registrations/home.example.com"
    assert_failure
    assert_output --partial "must be a provider name"
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --provider aimaestro.local
    assert_failure
    assert_output --partial "home.example.com (sender@acme.home.example.com)"
}

@test "send_routing: amp-reply leaves from the registration the original was sent to" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "second.example.org" "sender@acme.second.example.org"
    create_inbox_message "msg_3000_aa" "bob@team.other.net" "Question" "Hi"
    local f
    f=$(find "${AMP_DIR}/messages/inbox" -name 'msg_3000_aa.json')
    jq '.envelope.to = "sender@acme.second.example.org"' "$f" > "$f.t" && mv "$f.t" "$f"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-reply.sh" msg_3000_aa "Answer" --force 2>&1
    assert_success
    get_curl_calls | grep -q "https://api.second.example.org/v1/route"
}

@test "send_routing: amp-reply answers from the agent's second address when the mail was sent to it, and signs it" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    home_registration "second.example.org" "sender@acme.second.example.org"
    local reg="${AMP_DIR}/registrations/second.example.org.json" f
    jq '.formerAddresses = ["sender@agents.second.example.org"]' "$reg" > "$reg.t" && mv "$reg.t" "$reg"
    create_inbox_message "msg_3000_ab" "bob@team.other.net" "Question" "Hi"
    f=$(find "${AMP_DIR}/messages/inbox" -name 'msg_3000_ab.json')
    jq '.envelope.to = "sender@agents.second.example.org"' "$f" > "$f.t" && mv "$f.t" "$f"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-reply.sh" msg_3000_ab "Answer" --force 2>&1
    assert_success
    get_curl_calls | grep "https://api.second.example.org/v1/route" | grep -Eq '"from": *"sender@agents.second.example.org"'
    # Signed for that address: the signature is over from|to|...
    f=$(find "${AMP_DIR}/messages/sent" -name '*.json' | head -1)
    [ "$(jq -r '.envelope.from' "$f")" = "sender@agents.second.example.org" ]
    source_amp_helper
    local data; data="$(jq -r '.envelope | [.from, .to, .subject, .priority, (.in_reply_to // "")] | join("|")' "$f")|$(jq -cS '.payload' "$f" | tr -d '\n' | $OPENSSL_BIN dgst -sha256 -binary | base64 | tr -d '\n')"
    verify_signature "$data" "$(jq -r '.envelope.signature' "$f")" "${AMP_DIR}/keys/public.pem"
    # Mail to the main address: no 'from' in the request
    : > "${BATS_TEST_TMPDIR}/curl_calls.log"
    create_inbox_message "msg_3001_ab" "bob@team.other.net" "Question" "Hi"
    f=$(find "${AMP_DIR}/messages/inbox" -name 'msg_3001_ab.json')
    jq '.envelope.to = "sender@acme.second.example.org"' "$f" > "$f.t" && mv "$f.t" "$f"
    run bash "${SCRIPTS_DIR}/amp-reply.sh" msg_3001_ab "Answer" --force 2>&1
    assert_success
    get_curl_calls | grep -q "https://api.second.example.org/v1/route"
    ! get_curl_calls | grep -q '"from"'
}

@test "send_routing: amp-send --from takes only the agent's own addresses at that provider" {
    home_registration "home.example.com" "sender@acme.home.example.com"
    mock_curl "200" '{"id":"msg_ext_abc","status":"queued"}'
    run bash "${SCRIPTS_DIR}/amp-send.sh" "bob@team.other.net" "Hi" "Hello" --from "ceo@acme.home.example.com" 2>&1
    assert_failure
    assert_output --partial "is not an address of this agent"
    ! get_curl_calls | grep -q "/v1/route"
}
