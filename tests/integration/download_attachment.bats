#!/usr/bin/env bats
# amp-download confirms a file to the agent's own provider, only after the checks, and never to an address from the message.

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config "reader" "testorg"
    create_test_keys
    source_amp_helper
    export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
    mkdir -p "$BATS_TEST_TMPDIR/bin" "$AMP_REGISTRATIONS_DIR" "$AMP_INBOX_DIR/bob"
    # A curl that writes "hi" for a download and notes each method and address
    cat > "$BATS_TEST_TMPDIR/bin/curl" <<'SH'
#!/bin/bash
m=GET; while [ $# -gt 0 ]; do case "$1" in -X) m=$2; shift;; -o) o=$2; shift;; -H) [ "$2" = @- ] && h=$(cat); shift;; http*) u=$1;; esac; shift; done
echo "$m $u $h" >> "$CALLS"
[ "$m" = GET ] && printf 'hi\n' > "$o"
printf '\n200'
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/curl"
    echo '{"provider":"amp.example.com","apiUrl":"https://api.example.com","apiKey":"k1","address":"me@acme.amp.example.com"}' > "$AMP_REGISTRATIONS_DIR/amp.example.com.json"
    ID=att_1706648400_0123456789abcdef
    GOOD="sha256:$(printf 'hi\n' | openssl dgst -sha256 | sed 's/.* //')"
}

fetch() { # url digest
    jq -n --arg id "$ID" --arg url "$1" --arg d "$2" '{envelope:{version:"amp/0.1",id:"msg_1706648400_abc",from:"bob@acme.amp.example.com",to:"me@acme.amp.example.com",subject:"s",timestamp:"2026-12-22T00:00:00Z"},payload:{type:"request",message:"m",attachments:[{id:$id,filename:"a.txt",content_type:"text/plain",size:3,digest:$d,url:$url,scan_status:"basic_clean"}]}}' > "$AMP_INBOX_DIR/bob/msg_1706648400_abc.json"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash "$SCRIPTS_DIR/amp-download.sh" msg_1706648400_abc --all --dest "$BATS_TEST_TMPDIR/out"
    echo "$output"; cat "$CALLS"
}

@test "a file that passed the checks is confirmed to the agent's own provider" {
    fetch "https://api.example.com/v1/attachments/$ID/file?token=t" "$GOOD"
    [ "$status" -eq 0 ]
    [ "$(tail -1 "$CALLS")" = "DELETE https://api.example.com/v1/attachments/$ID Authorization: Bearer k1" ]
}

@test "a file with another digest is not confirmed" {
    fetch "https://api.example.com/v1/attachments/$ID/file?token=t" "sha256:$(printf '0%.0s' {1..64})"
    ! grep -q DELETE "$CALLS"
}

@test "a url on another host never causes a DELETE" {
    for url in "https://files.example.net/$ID" "https://api.example.com.evil.net/$ID" "https://api.example.com@evil.net/$ID" "http://api.example.com/$ID"; do
        fetch "$url" "$GOOD"
        ! grep -q DELETE "$CALLS" || return 1
    done
}
