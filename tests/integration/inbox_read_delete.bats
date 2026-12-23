#!/usr/bin/env bats
# =============================================================================
# Integration Tests: amp-inbox.sh, amp-read.sh, amp-delete.sh lifecycle
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config "testagent" "testorg"
    create_test_keys

    # Populate inbox with test messages
    create_inbox_message "msg_1000_aa" "alice@testorg.aimaestro.local" "First Message" "Hello from Alice"
    create_inbox_message "msg_1001_bb" "bob@testorg.aimaestro.local" "Second Message" "Hello from Bob"
}

# --- amp-inbox.sh ---

@test "inbox: lists messages" {
    run bash "${SCRIPTS_DIR}/amp-inbox.sh"
    assert_success
    assert_output --partial "First Message"
    assert_output --partial "Second Message"
}

@test "inbox: --json returns valid JSON" {
    run bash "${SCRIPTS_DIR}/amp-inbox.sh" --json
    assert_success
    # Parse as JSON to verify
    echo "$output" | jq . >/dev/null
}

@test "inbox: --json returns correct count" {
    run bash "${SCRIPTS_DIR}/amp-inbox.sh" --json
    assert_success
    local count
    count=$(echo "$output" | jq 'length')
    assert_equal "$count" "2"
}

@test "inbox: shows unread count" {
    run bash "${SCRIPTS_DIR}/amp-inbox.sh"
    assert_success
    assert_output --partial "2"
}

# --- amp-read.sh ---

@test "read: displays message content" {
    run bash "${SCRIPTS_DIR}/amp-read.sh" "msg_1000_aa"
    assert_success
    assert_output --partial "Hello from Alice"
}

@test "read: marks message as read" {
    bash "${SCRIPTS_DIR}/amp-read.sh" "msg_1000_aa" >/dev/null 2>&1

    # Check message status
    local msg_file
    msg_file=$(find "${AMP_DIR}/messages/inbox" -name "msg_1000_aa.json" | head -1)
    local status
    status=$(jq -r '.local.status // .metadata.status' "$msg_file")
    assert_equal "$status" "read"
}

@test "read: rejects invalid message ID" {
    run bash "${SCRIPTS_DIR}/amp-read.sh" "../../../etc/passwd"
    assert_failure
    assert_output --partial "Invalid message ID"
}

@test "read: reports not found for nonexistent message" {
    run bash "${SCRIPTS_DIR}/amp-read.sh" "msg_9999_zz"
    assert_failure
    assert_output --partial "not found"
}

# --- amp-delete.sh ---

@test "delete: removes message from inbox" {
    run bash "${SCRIPTS_DIR}/amp-delete.sh" "msg_1000_aa" --force
    assert_success

    # Verify file is gone
    local msg_file
    msg_file=$(find "${AMP_DIR}/messages/inbox" -name "msg_1000_aa.json" 2>/dev/null | head -1)
    [ -z "$msg_file" ]
}

@test "delete: rejects invalid message ID" {
    run bash "${SCRIPTS_DIR}/amp-delete.sh" "../../../etc/passwd" --force
    assert_failure
}

@test "delete: fails for nonexistent message" {
    run bash "${SCRIPTS_DIR}/amp-delete.sh" "msg_9999_zz" --force
    assert_failure
}

# --- Full lifecycle ---

@test "lifecycle: send → inbox → read → delete" {
    # This test starts fresh with just the pre-created messages
    # Verify messages are in inbox
    run bash "${SCRIPTS_DIR}/amp-inbox.sh" --json
    assert_success
    local initial_count
    initial_count=$(echo "$output" | jq 'length')
    assert_equal "$initial_count" "2"

    # Read first message
    run bash "${SCRIPTS_DIR}/amp-read.sh" "msg_1000_aa"
    assert_success

    # Delete first message
    run bash "${SCRIPTS_DIR}/amp-delete.sh" "msg_1000_aa" --force
    assert_success

    # Inbox should have 1 message
    run bash "${SCRIPTS_DIR}/amp-inbox.sh" --json
    assert_success
    local final_count
    final_count=$(echo "$output" | jq 'length')
    assert_equal "$final_count" "1"
}

@test "inbox: lists thousands of messages, more paths than one command line takes" {
    source_amp_helper
    local d; d="$AMP_INBOX_DIR/$(printf 's%.0s' {1..230})"
    mkdir -p "$d"
    # One awk: bats traces every step of a shell loop
    awk -v d="$d" 'BEGIN { for (i = 1; i <= 6100; i++) { f = d "/msg_2_" i ".json"; printf "{\"envelope\":{\"id\":\"msg_2_%d\",\"timestamp\":\"2026-01-01T00:00:00Z\"},\"local\":{\"status\":\"unread\"}}", i > f; close(f) } }'
    [ "$(list_inbox unread | jq length)" -eq 6102 ]
    [ "$(list_inbox all | jq length)" -eq 6102 ]
}

@test "a damaged message file does not hide the others, and a failed read never looks empty" {
    local d="${AMP_DIR}/messages/inbox/bob_acme"; mkdir -p "$d"
    printf '{"envelope":{"id":"msg_1_ok","from":"bob@acme.aimaestro.local","to":"a@acme.aimaestro.local","subject":"still here","timestamp":"2026-12-22T10:00:00Z","priority":"normal"},"payload":{"type":"notification","message":"x"},"local":{"status":"unread"}}' > "$d/msg_1_ok.json"
    printf '{"envelope":' > "$d/msg_2_bad.json"
    run "${SCRIPTS_DIR}/amp-inbox.sh"
    [ "$status" -eq 0 ]; [[ "$output" == *"still here"* && "$output" == *"not shown"*"msg_2_bad.json"* ]]
    mkdir -p "$BATS_TEST_TMPDIR/bin"; printf '#!/bin/bash\nfor a in "$@"; do [ "$a" = -s ] && exit 5; done\nexec "%s" "$@"\n' "$(command -v jq)" > "$BATS_TEST_TMPDIR/bin/jq"; chmod +x "$BATS_TEST_TMPDIR/bin/jq"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "${SCRIPTS_DIR}/amp-inbox.sh"
    [ "$status" -eq 1 ]; [[ "$output" == *"NOT empty"* && "$output" != *"No unread"* ]]
}
