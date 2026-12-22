#!/usr/bin/env bats
# Where attachment calls go: the provider's /v1, whatever form its apiUrl has.

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config "sender" "testorg"
    create_test_keys
    source_amp_helper
}

@test "attachment calls use the provider's /v1 for every form of apiUrl" {
    [ "$(amp_registration_base '{"provider":"amp.example.com","apiUrl":"https://api.example.com"}')" = "https://api.example.com/v1" ]
    [ "$(amp_registration_base '{"provider":"amp.example.com","apiUrl":"https://api.example.com/v1/"}')" = "https://api.example.com/v1" ]
    [ "$(amp_registration_base '{"provider":"acme.aimaestro.local","apiUrl":"http://localhost:23000/api/v1"}')" = "http://localhost:23000/api/v1" ]
}

@test "amp-send --attach asks an external provider at /v1/attachments/upload" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\ncat >/dev/null 2>&1 </dev/null\nfor a in "$@"; do case "$a" in http*) echo "$a" >> "%s/urls";; esac; done\nprintf "{}\\n404"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/curl"
    chmod +x "$BATS_TEST_TMPDIR/bin/curl"
    mkdir -p "$AMP_REGISTRATIONS_DIR"
    echo '{"provider":"amp.example.com","apiUrl":"https://api.example.com","apiKey":"k","address":"me@acme.amp.example.com"}' > "$AMP_REGISTRATIONS_DIR/amp.example.com.json"
    echo hi > "$BATS_TEST_TMPDIR/a.txt"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$SCRIPTS_DIR/amp-send.sh" bob@acme.amp.example.com s m --attach "$BATS_TEST_TMPDIR/a.txt"
    echo "$output"; cat "$BATS_TEST_TMPDIR/urls"
    [ "$status" -ne 0 ]
    grep -qx 'https://api.example.com/v1/attachments/upload' "$BATS_TEST_TMPDIR/urls"
    [[ "$output" == *"does not take attachments"* ]]
}
