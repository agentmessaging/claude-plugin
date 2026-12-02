#!/usr/bin/env bats
# AMP 04 local.from_name: the provider's name for the sender is shown next to the address, never instead of it.

setup() {
    load '../test_helper'
    setup_amp_env
    unset AMP_DIR
    AGENTS="${HOME}/.agent-messaging/agents"
    mkdir -p "${HOME}/agents/alice" "${HOME}/agents/bob"
    mock_curl "000" ""
    for n in alice bob; do
        (cd "${HOME}/agents/$n" && bash "${SCRIPTS_DIR}/amp-init.sh" --name $n --tenant acme >/dev/null 2>&1)
    done
    ALICE=$(jq -r '.alice' "${AGENTS}/.index.json")
    BOB=$(jq -r '.bob' "${AGENTS}/.index.json")
    cd "${HOME}/agents/alice"
    bash "${SCRIPTS_DIR}/amp-send.sh" --id "$ALICE" bob "hello" "a message" >/dev/null 2>&1
    MSG_FILE=$(ls "${AGENTS}/${BOB}"/messages/inbox/*/*.json | head -1)
    MSG_ID=$(jq -r '.envelope.id' "$MSG_FILE")
    cd "${HOME}/agents/bob"
}

@test "amp-read shows the provider's name next to the address" {
    jq '.local.from_name = "Alice Smith"' "$MSG_FILE" > "$MSG_FILE.tmp" && mv "$MSG_FILE.tmp" "$MSG_FILE"
    run bash "${SCRIPTS_DIR}/amp-read.sh" --id "$BOB" "$MSG_ID" --no-mark-read
    assert_success
    assert_output --partial "From:     Alice Smith <alice@"
}

@test "amp-inbox shows the provider's name next to the address" {
    jq '.local.from_name = "Alice Smith"' "$MSG_FILE" > "$MSG_FILE.tmp" && mv "$MSG_FILE.tmp" "$MSG_FILE"
    run bash "${SCRIPTS_DIR}/amp-inbox.sh" --id "$BOB"
    assert_success
    assert_output --partial "From: Alice Smith <alice@"
}

@test "without local.from_name only the address shows" {
    run bash "${SCRIPTS_DIR}/amp-read.sh" --id "$BOB" "$MSG_ID" --no-mark-read
    assert_success
    assert_output --regexp "From:     alice@"
    refute_output --partial "<alice@"
}
