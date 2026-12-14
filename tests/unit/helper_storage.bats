#!/usr/bin/env bats
# =============================================================================
# Tests: save_to_inbox(), save_to_sent(), find_message_file(), list_inbox()
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config "testagent" "testorg"
    create_test_keys
    source_amp_helper
}

# --- save_to_inbox ---

@test "save_to_inbox: creates file in sender subdirectory" {
    local msg='{"envelope":{"id":"msg_1000_aa","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local result
    result=$(save_to_inbox "$msg" "false")
    [ -f "$result" ]
    # Check sender subdirectory exists
    echo "$result" | grep -q "inbox/alice_testorg_aimaestro_local"
}

@test "save_to_inbox: replay protection rejects duplicate message ID" {
    local msg='{"envelope":{"id":"msg_1000_bb","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'

    # First save succeeds
    save_to_inbox "$msg" "false" >/dev/null

    # Second save should fail (replay)
    run save_to_inbox "$msg" "false"
    assert_failure
    assert_output --partial "Replay detected"
}

@test "save_to_inbox: adds received_at to local metadata" {
    local msg='{"envelope":{"id":"msg_1000_cc","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local result
    result=$(save_to_inbox "$msg" "false")
    local received_at
    received_at=$(jq -r '.local.received_at' "$result")
    [ -n "$received_at" ]
    [ "$received_at" != "null" ]
}

@test "save_to_inbox: sets status to unread" {
    local msg='{"envelope":{"id":"msg_1000_dd","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local result
    result=$(save_to_inbox "$msg" "false")
    local status
    status=$(jq -r '.local.status' "$result")
    assert_equal "$status" "unread"
}

@test "save_to_inbox: an existing inbox file is not replaced" {
    # A copy another writer made (or one already read), not in replay_db: its content must stay
    local msg='{"envelope":{"id":"msg_1000_ee","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local dir="${AMP_INBOX_DIR}/alice_testorg_aimaestro_local"
    mkdir -p "$dir"
    echo '{"envelope":{"id":"msg_1000_ee"},"local":{"status":"read"},"security":{"verified_by":"host"}}' > "${dir}/msg_1000_ee.json"
    local before
    before=$(cat "${dir}/msg_1000_ee.json")

    run save_to_inbox "$msg" "false"
    assert_success
    assert_output --partial "already delivered"
    assert_output --partial "${dir}/msg_1000_ee.json"
    assert_equal "$(cat "${dir}/msg_1000_ee.json")" "$before"
    assert_equal "$(jq -r '.local.status' "${dir}/msg_1000_ee.json")" "read"
    # Not recorded again in replay_db
    [ -z "$(grep -F "msg_1000_ee|" "${AMP_DIR}/replay_db" 2>/dev/null)" ]
}

@test "save_to_inbox: a file written by another writer after the check is kept" {
    local msg='{"envelope":{"id":"msg_1000_hh","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local dir="${AMP_INBOX_DIR}/alice_testorg_aimaestro_local"
    mkdir -p "$dir"
    echo '{"local":{"status":"read"}}' > "${dir}/msg_1000_hh.json"
    # The check misses it, as when the other writer lands between the check and the write
    amp_already_delivered() { return 1; }

    run save_to_inbox "$msg" "false"
    assert_success
    assert_output --partial "already delivered"
    assert_equal "$(jq -c '.' "${dir}/msg_1000_hh.json")" '{"local":{"status":"read"}}'
    [ -z "$(grep -F "msg_1000_hh|" "${AMP_DIR}/replay_db" 2>/dev/null)" ]
}

@test "save_to_inbox: a failed write returns an error and records nothing" {
    [ "$(id -u)" = 0 ] && skip "root ignores folder permissions"
    local msg='{"envelope":{"id":"msg_1000_ii","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local dir="${AMP_INBOX_DIR}/alice_testorg_aimaestro_local"
    mkdir -p "$dir"
    chmod 500 "$dir"
    run save_to_inbox "$msg" "false"
    chmod 700 "$dir"
    assert_failure
    assert_output --partial "could not save"
    [ ! -e "${dir}/msg_1000_ii.json" ]
    [ -z "$(grep -F "msg_1000_ii|" "${AMP_DIR}/replay_db" 2>/dev/null)" ]
}

@test "save_to_inbox: an archived id is not written to the inbox" {
    local msg='{"envelope":{"id":"msg_1000_ff","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    mkdir -p "${AMP_MESSAGES_DIR}/archived/alice_testorg_aimaestro_local"
    echo '{"envelope":{"id":"msg_1000_ff"},"local":{"status":"archived"}}' > "${AMP_MESSAGES_DIR}/archived/alice_testorg_aimaestro_local/msg_1000_ff.json"

    run save_to_inbox "$msg" "false"
    assert_success
    assert_output --partial "already delivered"
    [ ! -e "${AMP_INBOX_DIR}/alice_testorg_aimaestro_local/msg_1000_ff.json" ]
    [ -z "$(grep -F "msg_1000_ff|" "${AMP_DIR}/replay_db" 2>/dev/null)" ]
}

@test "save_to_inbox: a provider-assigned id already in another sender folder is not rewritten" {
    local id="3f2a9c1e-0b7d-4e55-9a21-6c8d0e4f7b12"
    local msg='{"envelope":{"id":"'"$id"'","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    mkdir -p "${AMP_INBOX_DIR}/other_sender"
    echo '{"local":{"status":"read"}}' > "${AMP_INBOX_DIR}/other_sender/${id}.json"

    run save_to_inbox "$msg" "false"
    assert_success
    [ ! -e "${AMP_INBOX_DIR}/alice_testorg_aimaestro_local/${id}.json" ]
    assert_equal "$(jq -r '.local.status' "${AMP_INBOX_DIR}/other_sender/${id}.json")" "read"
}

@test "save_to_inbox: a new message is written and leaves no temp file" {
    local msg='{"envelope":{"id":"msg_1000_gg","from":"alice@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Hi","priority":"normal","signature":null},"payload":{"type":"notification","message":"Hello","context":null}}'
    local result
    result=$(save_to_inbox "$msg" "false")
    assert_equal "$result" "${AMP_INBOX_DIR}/alice_testorg_aimaestro_local/msg_1000_gg.json"
    assert_equal "$(jq -r '.payload.message' "$result")" "Hello"
    grep -qF "msg_1000_gg|" "${AMP_DIR}/replay_db"
    [ -z "$(find "$AMP_INBOX_DIR" -name '.amp-new.*')" ]
}

# --- save_to_sent ---

@test "save_to_sent: creates file in recipient subdirectory" {
    local msg='{"envelope":{"id":"msg_2000_aa","from":"testagent@testorg.aimaestro.local","to":"bob@testorg.aimaestro.local","subject":"Reply","priority":"normal"},"payload":{"type":"notification","message":"Response","context":null}}'
    local result
    result=$(save_to_sent "$msg")
    [ -f "$result" ]
    echo "$result" | grep -q "sent/bob_testorg_aimaestro_local"
}

@test "save_to_sent: adds sent_at to local metadata" {
    local msg='{"envelope":{"id":"msg_2000_bb","from":"testagent@testorg.aimaestro.local","to":"bob@testorg.aimaestro.local","subject":"Reply","priority":"normal"},"payload":{"type":"notification","message":"Response","context":null}}'
    local result
    result=$(save_to_sent "$msg")
    local sent_at
    sent_at=$(jq -r '.local.sent_at' "$result")
    [ -n "$sent_at" ]
    [ "$sent_at" != "null" ]
}

# --- find_message_file ---

@test "find_message_file: finds message in sender subdirectory" {
    create_inbox_message "msg_3000_aa" "alice@testorg.aimaestro.local" "Test" "Hello"
    local result
    result=$(find_message_file "msg_3000_aa" "${AMP_DIR}/messages/inbox")
    [ -n "$result" ]
    [ -f "$result" ]
}

@test "find_message_file: finds message in flat structure (backward compat)" {
    # Create message directly in inbox root (old flat structure)
    echo '{"envelope":{"id":"msg_3000_bb"}}' > "${AMP_DIR}/messages/inbox/msg_3000_bb.json"
    local result
    result=$(find_message_file "msg_3000_bb" "${AMP_DIR}/messages/inbox")
    [ -n "$result" ]
}

@test "find_message_file: finds msg_ file when given the msg- spelling AI Maestro shows" {
    create_inbox_message "msg_3000_cc" "alice@testorg.aimaestro.local" "Test" "Hello"
    local result
    result=$(find_message_file "msg-3000-cc" "${AMP_DIR}/messages/inbox")
    [ -n "$result" ]
    [ -f "$result" ]
}

@test "find_message_file: finds msg- file when given the msg_ spelling" {
    echo '{"envelope":{"id":"msg-3000-dd"}}' > "${AMP_DIR}/messages/inbox/msg-3000-dd.json"
    local result
    result=$(find_message_file "msg_3000_dd" "${AMP_DIR}/messages/inbox")
    [ -n "$result" ]
}

@test "find_message_file: returns failure for nonexistent message" {
    run find_message_file "msg_9999_zz" "${AMP_DIR}/messages/inbox"
    assert_failure
}

@test "find_message_file: rejects invalid message ID" {
    run find_message_file "../../../etc/passwd" "${AMP_DIR}/messages/inbox"
    assert_failure
}

# --- list_inbox ---

@test "list_inbox: returns empty array when no messages" {
    local result
    result=$(list_inbox)
    assert_equal "$result" "[]"
}

@test "list_inbox: lists messages from sender subdirectories" {
    create_inbox_message "msg_4000_aa" "alice@testorg.aimaestro.local" "First" "Hello"
    create_inbox_message "msg_4001_bb" "bob@testorg.aimaestro.local" "Second" "Hi"

    local result
    result=$(list_inbox)
    local count
    count=$(echo "$result" | jq 'length')
    assert_equal "$count" "2"
}

@test "list_inbox: filters by status" {
    create_inbox_message "msg_5000_aa" "alice@testorg.aimaestro.local" "Unread" "Hello"

    # Mark one as read
    local msg_file
    msg_file=$(find_message_file "msg_5000_aa" "${AMP_DIR}/messages/inbox")
    jq '.local.status = "read"' "$msg_file" > "${msg_file}.tmp" && mv "${msg_file}.tmp" "$msg_file"

    create_inbox_message "msg_5001_bb" "bob@testorg.aimaestro.local" "Still Unread" "Hi"

    local unread
    unread=$(list_inbox "unread")
    local count
    count=$(echo "$unread" | jq 'length')
    assert_equal "$count" "1"
}

@test "list_inbox: returns messages sorted by timestamp (newest first)" {
    create_inbox_message "msg_4000_aa" "alice@testorg.aimaestro.local" "Older" "Hello"

    # Create a newer message with later timestamp
    local sender_dir
    sender_dir=$(echo "bob@testorg.aimaestro.local" | sed 's/[@.]/_/g' | sed 's/[^a-zA-Z0-9_-]//g')
    mkdir -p "${AMP_DIR}/messages/inbox/${sender_dir}"
    cat > "${AMP_DIR}/messages/inbox/${sender_dir}/msg_4001_bb.json" << 'EOF'
{"envelope":{"id":"msg_4001_bb","from":"bob@testorg.aimaestro.local","to":"testagent@testorg.aimaestro.local","subject":"Newer","priority":"normal","timestamp":"2025-01-02T12:00:00Z"},"payload":{"type":"notification","message":"Hi"},"local":{"status":"unread"}}
EOF

    local result
    result=$(list_inbox)
    local first_subject
    first_subject=$(echo "$result" | jq -r '.[0].envelope.subject')
    assert_equal "$first_subject" "Newer"
}
