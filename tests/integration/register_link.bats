#!/usr/bin/env bats
# amp-register --link: approval link (AMP spec 17). The stub curl plays the provider and checks the poll signature.
setup() {
    load '../test_helper'
    setup_amp_env
    export AMP_E2E=off
    create_test_config "alice" "default"
    create_test_keys
    export OPENSSL_STUB; OPENSSL_STUB=$(_find_openssl) || skip "No Ed25519-capable OpenSSL available"
    D="$BATS_TEST_TMPDIR"; REG="${AMP_DIR}/registrations/amp.example.com.json"; STATE="${AMP_DIR}/device-request-amp.example.com.json"
    mkdir -p "$D/bin"; cp "${AMP_DIR}/keys/public.pem" "$D/pub.pem"; echo pending > "$D/mode"
    printf '#!/bin/bash\necho "$1" >> "%s/sleeps"\n' "$D" > "$D/bin/sleep"
    cat > "$D/bin/curl" <<'MOCK'
#!/bin/bash
d="$(cd "$(dirname "$0")/.." && pwd)"; body="" prev="" url=""
for a in "$@"; do [ "$prev" = --data-binary ] && body=$(cat "${a#@}"); case "$a" in http*) url="$a" ;; esac; prev="$a"; done
cat > /dev/null; printf '%s %s\n' "$url" "$body" >> "$d/calls.log"; mode=$(cat "$d/mode")
C=ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8
case "$url" in
  */v1/auth/device-requests)
    [ "$mode" = none ] && { printf '{"error":"not_found"}\n404'; exit; }
    u="https://amp.example.com/device?user_code=WDJB-MJHT"; [ "$mode" = badurl ] && u="javascript:alert(1)"
    printf '{"device_code":"%s","user_code":"WDJB-MJHT","verification_url":"%s","expires_in":600,"poll_interval":5}\n201' "$C" "$u" ;;
  https://api.amp.example.com/v1/auth/device-requests/poll)
    t=$(jq -r .timestamp_ms <<< "$body"); jq -r .signature <<< "$body" | openssl base64 -d -A > "$d/sig"
    printf 'amp-device-poll:v1|api.amp.example.com|%s|%s' "$C" "$t" > "$d/msg"
    "$OPENSSL_STUB" pkeyutl -verify -pubin -inkey "$d/pub.pem" -rawin -in "$d/msg" -sigfile "$d/sig" >/dev/null 2>&1 || { printf '{"error":"invalid_signature"}\n401'; exit; }
    case "$mode" in
      approved) printf '{"status":"approved","address":"alice2@acme.amp.example.com","api_key":"amp_live_sk_LINK"}\n200' ;;
      slow) echo approved > "$d/mode"; printf '{"status":"slow_down","poll_interval":17}\n429' ;;
      down) echo approved > "$d/mode"; printf '\n000' ;;
      *) printf '{"status":"%s"}\n200' "$mode" ;;
    esac ;;
esac
MOCK
    chmod +x "$D/bin/curl" "$D/bin/sleep"; export PATH="$D/bin:$PATH"
}
go() { run "${SCRIPTS_DIR}/amp-register.sh" --provider amp.example.com --link; }

@test "first run prints the link, keeps the device code private, ends with 75" {
    go; [ "$status" -eq 75 ]
    [[ "$output" == *"https://amp.example.com/device?user_code=WDJB-MJHT"* && "$output" == *SHA256:* && "$output" != *ICEiIyQl* ]]
    [ -n "$(find "$STATE" -perm 600)" ]; [ ! -f "$REG" ]
}
@test "approved: a signed poll stores the final address and key, and removes the request" {
    go; echo approved > "$D/mode"; go; [ "$status" -eq 0 ]
    [ "$(jq -r '.address+" "+.tenant+" "+.agentName+" "+.apiKey' "$REG")" = "alice2@acme.amp.example.com acme alice2 amp_live_sk_LINK" ]
    [ ! -f "$STATE" ]; [[ "$output" != *amp_live_sk_LINK* ]]; [ "$(grep -c 'device-requests {' "$D/calls.log")" -eq 1 ]
}
@test "slow_down and a lost connection are not an outcome; timestamps only grow" {
    go; echo slow > "$D/mode"; go; [ "$status" -eq 0 ]; grep -qx 17 "$D/sleeps"
    rm "$REG"; echo pending > "$D/mode"; go; echo down > "$D/mode"; go; [ "$status" -eq 0 ]
    [ -z "$(grep poll "$D/calls.log" | tail -2 | grep -o '"timestamp_ms":[0-9]*' | sort | uniq -d)" ]
}
@test "denied and expired stop clearly and forget the request" {
    for m in denied expired; do echo pending > "$D/mode"; go; echo $m > "$D/mode"; go
        [ "$status" -eq 1 ]; [[ "$output" == *"for a new"* ]]; [ ! -f "$STATE" ]; [ ! -f "$REG" ]; done
}
@test "an old request is replaced by a new link" {
    go; jq '.expires = 1' "$STATE" > "$D/s"; cp "$D/s" "$STATE"; go; [ "$status" -eq 75 ]
    [ "$(grep -c 'device-requests {' "$D/calls.log")" -eq 2 ]
}
@test "a provider without links, or with an unsafe link, is refused" {
    echo none > "$D/mode"; go; [ "$status" -eq 1 ]; [[ "$output" == *"does not offer approval links"* ]]
    echo badurl > "$D/mode"; go; [ "$status" -eq 1 ]; [[ "$output" != *javascript* ]]; [ ! -f "$STATE" ]
}
