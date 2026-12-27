#!/usr/bin/env bats
# =============================================================================
# Integration: encryption channels (AMP 14.18) between two agents at an outside provider
# =============================================================================

PROV=amp.example.com
ALICE=alice@testorg.amp.example.com
BOB=bob@testorg.amp.example.com

setup() {
    load '../test_helper'
    setup_amp_env
    node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 24 ? 0 : 1)' 2>/dev/null || skip "needs Node.js 24"
    OPENSSL=$(_find_openssl); [ -n "$OPENSSL" ] || skip "No Ed25519-capable OpenSSL available"
    STATE="${BATS_TEST_TMPDIR}/provider.json"
    A="${HOME}/.agent-messaging/agents/aaaaaaaa-0000-4000-a000-000000000001"
    B="${HOME}/.agent-messaging/agents/bbbbbbbb-0000-4000-a000-000000000002"
    make_agent "$A" alice; make_agent "$B" bob
    jq -n --arg a "$ALICE" --arg b "$BOB" --arg pa "$(cat "$A/keys/public.pem")" --arg pb "$(cat "$B/keys/public.pem")" \
        '{agents: {($a): {api_key: "key-alice", public_key: $pa}, ($b): {api_key: "key-bob", public_key: $pb}}, channels: [], pending: []}' > "$STATE"
    node "${TESTS_DIR}/fixtures/channel-provider.mjs" "$STATE" "${BATS_TEST_TMPDIR}/port" 3>&- &
    PROVIDER_PID=$!
    for _ in $(seq 50); do [ -s "${BATS_TEST_TMPDIR}/port" ] && break; sleep 0.1; done
    for d in "$A" "$B"; do
        jq --arg u "http://127.0.0.1:$(cat "${BATS_TEST_TMPDIR}/port")" '.apiUrl = $u | .routeUrl = ($u + "/v1/route")' \
            "$d/registrations/$PROV.json" > "$d/r.tmp" && mv "$d/r.tmp" "$d/registrations/$PROV.json"
    done
}

teardown() {
    if [ -n "${PROVIDER_PID:-}" ]; then kill "$PROVIDER_PID" 2>/dev/null; wait "$PROVIDER_PID" 2>/dev/null; fi
    true
}

make_agent() {
    local dir="$1" name="$2"
    mkdir -p "$dir/keys" "$dir/messages/inbox" "$dir/messages/sent" "$dir/registrations"
    new_identity "$dir"
    jq -n --arg n "$name" '{version: "1.1", agent: {name: $n, tenant: "testorg", address: ($n + "@testorg.aimaestro.local")}}' > "$dir/config.json"
    jq -n --arg n "$name" --arg p "$PROV" '{provider: $p, agentName: $n, tenant: "testorg", address: ($n + "@testorg." + $p), apiKey: ("key-" + $n)}' > "$dir/registrations/$PROV.json"
}
new_identity() {
    "$OPENSSL" genpkey -algorithm Ed25519 -out "$1/keys/private.pem" 2>/dev/null
    "$OPENSSL" pkey -in "$1/keys/private.pem" -pubout -out "$1/keys/public.pem" 2>/dev/null
}

as() { local dir="$1"; shift; AMP_DIR="$dir" "$@"; }
enc() { as "$1" bash "${SCRIPTS_DIR}/amp-encryption.sh" "${@:2}" < /dev/null; }
say() { as "$1" bash "${SCRIPTS_DIR}/amp-send.sh" "${@:2}" < /dev/null; }
fetch() { as "$1" bash "${SCRIPTS_DIR}/amp-fetch.sh"; }
edit() { jq "$@" "$STATE" > "$STATE.x" && mv "$STATE.x" "$STATE"; }
editch() { local d="$1"; shift; jq "$@" "$d/e2e/channels.json" > "$d/c.x" && mv "$d/c.x" "$d/e2e/channels.json"; }
newest() { ls -t "$1"/messages/inbox/*/*.json | head -1; }
open_channel() { enc "$A" ask "$BOB" && enc "$B" accept "$ALICE" && enc "$A" channels; }

@test "channels: ask, accept, then text is encrypted without --encrypt, both ways, with one safety number" {
    run enc "$A" ask "$BOB"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$(enc "$B" channels)" == *"$ALICE asks for a channel"* ]]
    [ "$(jq '.channels[0].accept' "$STATE")" = "null" ]    # listing an ask does not accept it
    run enc "$B" accept "$ALICE"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    na=$(enc "$A" channels --json | jq -r '.[0].safety_number'); nb=$(enc "$B" channels --json | jq -r '.[0].safety_number')
    [ "${#na}" -eq 71 ] && [ "$na" = "$nb" ]

    run say "$A" "$BOB" "Plan" "the secret plan"
    [ "$status" -eq 0 ] && [[ "$output" == *"end-to-end encrypted"* ]] || { echo "$output"; false; }
    ! grep -q "secret plan" "$STATE"
    fetch "$B"
    id=$(jq -r '.envelope.id' "$(newest "$B")")
    run as "$B" bash "${SCRIPTS_DIR}/amp-read.sh" "$id"
    [[ "$output" == *"the secret plan"* && "$output" == *"Encrypted: yes"* ]] || { echo "$output"; false; }
    run as "$B" bash "${SCRIPTS_DIR}/amp-reply.sh" "$id" "the secret answer"
    [ "$status" -eq 0 ] && [[ "$output" == *"end-to-end encrypted"* ]] || { echo "$output"; false; }
    ! grep -q "secret answer" "$STATE"
}

@test "channels: the safety number is computed as in the specification (14.18.5)" {
    cat > "${BATS_TEST_TMPDIR}/n.js" <<'JS'
const c = require("node:crypto"), [a, fa, b, fb] = process.argv.slice(2)
const n = (x, f) => (BigInt("0x" + c.createHash("sha256").update(`amp-safety-number-v1\n${x}\n${f}`).digest("hex")) % 10n ** 30n).toString().padStart(30, "0")
console.log([n(a, fa), n(b, fb)].sort().join("").match(/.{5}/g).join(" "))
JS
    [ "$(node "${BATS_TEST_TMPDIR}/n.js" alice@acme.example.com "SHA256:K9gGyX8OAK8aH8Myj6djqSaXI8jbj6xPk69x2xhtbpA=" bob@globex.example.com "SHA256:gbY32PzSxtpjWeaWMROhFw3nleS3JbhNHgtM/Z7FjOk=")" \
        = "27260 01377 13225 27701 97916 93835 93915 76302 82263 27343 17409 52172" ]
    open_channel
    fa=$(jq -r '.channels[0].ask.from_identity_fingerprint' "$STATE"); fb=$(jq -r '.channels[0].ask.to_identity_fingerprint' "$STATE")
    [ "$(enc "$A" channels --json | jq -r '.[0].safety_number')" = "$(node "${BATS_TEST_TMPDIR}/n.js" "$ALICE" "$fa" "$BOB" "$fb")" ]
}

@test "channels: a person must agree first; the agent that said yes then accepts by itself at its next mail check" {
    edit '.person = true'
    run enc "$A" ask "$BOB"
    [[ "$output" == *"A person on your side must agree"* ]] || { echo "$output"; false; }
    [[ "$(enc "$B" channels)" == *"No encryption channels"* ]]
    edit --arg a "$ALICE" '.channels[0].agreed = [$a]'
    run enc "$B" accept "$ALICE"
    [ "$status" -eq 0 ] && [[ "$output" == *"after that this agent accepts by itself"* ]] || { echo "$output"; false; }
    [ "$(jq '.channels[0].accept' "$STATE")" = "null" ]
    edit --arg a "$ALICE" --arg b "$BOB" '.channels[0].agreed = [$a, $b]'
    editch "$B" '.providers = {}'    # an hour later
    fetch "$B"
    [ "$(jq -r '.channels[0].accept.from' "$STATE")" = "$BOB" ]
    enc "$B" channels | grep -q "$ALICE: encrypted"
}

@test "channels: after an end, by the agent or by the provider, nothing goes in plaintext until the operator allows it" {
    open_channel
    edit '.channels[0].ended_by = "provider"'
    run say "$A" "$BOB" "Old list" "still encrypted?"
    [ "$status" -ne 0 ] || { echo "$output"; false; }
    [ "$(jq '.pending | length' "$STATE")" = "0" ]
    run say "$A" "$BOB" "Plain" "leak me"
    [ "$status" -ne 0 ] && [[ "$output" == *"has ended"* ]] || { echo "$output"; false; }
    run enc "$A" allow-plain "$BOB"    # no terminal: an agent cannot just run it
    [ "$status" -ne 0 ] && [[ "$output" == *"decision for your operator"* ]] || { echo "$output"; false; }
    [ "$(jq '.pending | length' "$STATE")" = "0" ]

    run enc "$B" channels
    [[ "$output" == *"the channel ended (provider)"* ]] || { echo "$output"; false; }

    # The operator's yes, given to the helper directly
    reg="$A/registrations/$PROV.json"
    jq -c --arg p "$BOB" '{base: "http://x/v1", own: [.address], peer: $p}' "$reg" | AMP_DIR="$A" node "${SCRIPTS_DIR}/amp-e2e.mjs" channel allow-plain
    run say "$A" "$BOB" "Plain" "allowed now"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    enc "$A" channels >/dev/null    # the ended channel in the list does not block it again
    run say "$A" "$BOB" "Plain" "still allowed"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "channels: end is signed, ends both sides, and an ended channel never comes back" {
    open_channel
    run enc "$B" end "$ALICE"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(jq -r '.channels[0].end.from' "$STATE")" = "$BOB" ]
    [[ "$(enc "$A" channels)" == *"the channel ended ($BOB)"* ]]
    edit '.channels[0] |= del(.end, .ended_by)'    # the provider says it is active again
    [[ "$(enc "$A" channels)" != *"encrypted since"* ]]
    run say "$A" "$BOB" "Back" "again?"
    [ "$status" -ne 0 ]
    # a new channel lifts it
    edit '.channels[0].ended_by = "agent"'
    open_channel
    run say "$A" "$BOB" "New" "in the new channel"
    [ "$status" -eq 0 ] && [[ "$output" == *"end-to-end encrypted"* ]] || { echo "$output"; false; }
}

@test "channels: an agent that lost its state still treats an ended channel as one that was active" {
    open_channel
    enc "$B" end "$ALICE"
    rm "$A/e2e/channels.json"
    enc "$A" channels
    run say "$A" "$BOB" "Plain" "leak me"
    [ "$status" -ne 0 ] && [[ "$output" == *"has ended"* ]] || { echo "$output"; false; }
}

@test "channels: a channel whose statements were changed, or that this agent never signed, is not used" {
    open_channel
    rm "$A/e2e/channels.json"
    edit '.channels[0].accept.at = "2026-01-01T00:00:00Z"'
    run enc "$A" channels
    [[ "$output" == *"not used"* && "$output" != *"encrypted since"* ]] || { echo "$output"; false; }
}

@test "channels: another identity key for the other agent ends the use of it, and trust-key needs the operator" {
    open_channel
    new_identity "$B"
    edit --arg b "$BOB" --arg k "$(cat "$B/keys/public.pem")" '.agents[$b].public_key = $k'
    run say "$A" "$BOB" "Who" "are you?"
    [ "$status" -ne 0 ] && [[ "$output" == *"another identity key"* ]] || { echo "$output"; false; }
    [ "$(jq '.pending | length' "$STATE")" = "0" ]
    run enc "$A" trust-key "$BOB"
    [ "$status" -ne 0 ] && [[ "$output" == *"decision for your operator"* ]] || { echo "$output"; false; }
}

@test "channels: plaintext inside a channel is not shown; plaintext from before it is shown as not encrypted" {
    say "$B" "$ALICE" "Before" "written before the channel"
    open_channel
    fetch "$A"
    run as "$A" bash "${SCRIPTS_DIR}/amp-read.sh" "$(jq -r '.envelope.id' "$(newest "$A")")"
    [[ "$output" == *"written before the channel"* && "$output" == *"Encrypted: no"* ]] || { echo "$output"; false; }

    # A provider that lets plaintext through while the channel is active, ten minutes in
    editch "$B" '.pairs = {}'
    edit '.accept_plaintext = true'
    say "$B" "$ALICE" "Sneaky subject" "sneaky text"
    edit '.pending[0].envelope.timestamp = (now + 600 | todate)'
    fetch "$A"
    f=$(grep -l "sneaky text" "$A"/messages/inbox/*/*.json)
    run as "$A" bash "${SCRIPTS_DIR}/amp-read.sh" "$(jq -r '.envelope.id' "$f")"
    [[ "$output" == *"Encrypted: NO"* && "$output" != *"sneaky text"* && "$output" != *"Sneaky subject"* ]] || { echo "$output"; false; }
    run as "$A" bash "${SCRIPTS_DIR}/amp-inbox.sh" --all
    [[ "$output" != *"neaky"* ]] || { echo "$output"; false; }
    run as "$A" bash "${SCRIPTS_DIR}/amp-read.sh" "$(jq -r '.envelope.id' "$f")" --json
    [[ "$output" != *"sneaky"* ]] || { echo "$output"; false; }
}

@test "channels: a plaintext send that the provider refuses updates the list, and sends nothing by itself" {
    enc "$A" ask "$BOB"; enc "$B" accept "$ALICE"
    run say "$A" "$BOB" "Hi" "sent before A knew"
    [ "$status" -ne 0 ] && [[ "$output" == *"Encryption with this address has changed"* ]] || { echo "$output"; false; }
    [ "$(jq '.pending | length' "$STATE")" = "0" ]
    run say "$A" "$BOB" "Hi" "again"
    [ "$status" -eq 0 ] && [[ "$output" == *"end-to-end encrypted"* ]] || { echo "$output"; false; }
}

@test "channels: a wrong clock makes no key and signs nothing" {
    edit '.date = "Thu, 01 Jan 2032 00:00:00 GMT"'
    run enc "$A" ask "$BOB"
    [ "$status" -ne 0 ] && [[ "$output" == *"clock"* ]] || { echo "$output"; false; }
    [ ! -e "$A/keys/encryption/keys.json" ] && [ "$(jq '.channels | length' "$STATE")" = "0" ]
}

@test "channels: a damaged state file stops sending to outside addresses, not reading" {
    open_channel
    say "$B" "$ALICE" "Hello" "readable"
    fetch "$A"; as "$A" bash "${SCRIPTS_DIR}/amp-inbox.sh" --all
    echo "{broken" > "$A/e2e/channels.json"
    run say "$A" "$BOB" "x" "leak me"
    [ "$status" -ne 0 ] && [[ "$output" == *"cannot be read"* ]] || { echo "$output"; false; }
    [ "$(jq '.pending | length' "$STATE")" = "0" ]
    run as "$A" bash "${SCRIPTS_DIR}/amp-read.sh" "$(jq -r '.envelope.id' "$(newest "$A")")"
    [ "$status" -eq 0 ] && [[ "$output" == *"readable"* ]] || { echo "$output"; false; }
}

@test "channels: a provider without them: commands say so, plaintext works as always" {
    edit '.off = true'
    run enc "$A" ask "$BOB"
    [ "$status" -ne 0 ] && [[ "$output" == *"does not offer"* ]] || { echo "$output"; false; }
    run say "$A" "$BOB" "Hi" "plain"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    fetch "$B"
    run as "$B" bash "${SCRIPTS_DIR}/amp-read.sh" "$(jq -r '.envelope.id' "$(newest "$B")")"
    [[ "$output" == *"plain"* && "$output" != *"Encrypted:"* ]] || { echo "$output"; false; }
}

@test "channels: switched off at the provider, an open channel has ended and the operator can allow plaintext" {
    open_channel
    edit '.off = true | .channels = []'
    run enc "$A" channels
    [[ "$output" == *"the channel ended (provider)"*"allow-plain"* ]] || { echo "$output"; false; }
    run say "$A" "$BOB" "Plain" "leak me"
    [ "$status" -ne 0 ] && [[ "$output" == *"has ended"* ]] || { echo "$output"; false; }
}

@test "channels: plaintext sent after the provider ended the channel is shown, though this agent saw the end later" {
    open_channel
    edit '.channels[0] += {ended_by: "provider", ended_at: (now + 600 | todate)}'
    enc "$B" channels; editch "$B" '.pairs = {}'
    say "$B" "$ALICE" "Inside" "inside text"; say "$B" "$ALICE" "After" "after text"
    edit '.pending[0].envelope.timestamp = (now + 500 | todate) | .pending[1].envelope.timestamp = (now + 700 | todate)'
    fetch "$A"
    run as "$A" bash "${SCRIPTS_DIR}/amp-inbox.sh" --all
    enc "$A" channels
    run as "$A" bash "${SCRIPTS_DIR}/amp-inbox.sh" --all
    [[ "$output" == *"After"* && "$output" != *"Inside"* ]] || { echo "$output"; false; }
}

@test "channels: one that disappears from the list has ended" {
    open_channel
    edit '.channels = []'
    [[ "$(enc "$A" channels)" == *"the channel ended (provider)"* ]]
    run say "$A" "$BOB" "Plain" "leak me"
    [ "$status" -ne 0 ] && [ "$(jq '.pending | length' "$STATE")" = "0" ]
}

@test "channels: a provider that lost this agent's key gets it again, but never an older one than it has" {
    open_channel
    edit --arg a "$ALICE" '.agents[$a].encryption_keys = []'
    editch "$A" '.providers = {}'
    enc "$A" channels
    [ "$(jq --arg a "$ALICE" '.agents[$a].encryption_keys | length' "$STATE")" = "1" ]
    edit --arg a "$ALICE" '.agents[$a].encryption_keys[0] |= (.fingerprint = "SHA256:other" | .created_at = "2099-01-01T00:00:00Z")'
    editch "$A" '.providers = {}'
    run enc "$A" channels
    [[ "$output" == *"another copy of this agent"* ]] || { echo "$output"; false; }
    [ "$(jq -r --arg a "$ALICE" '.agents[$a].encryption_keys[0].fingerprint' "$STATE")" = "SHA256:other" ]
}

@test "channels: from another address of the same agent, nothing goes in plaintext to a channel peer" {
    open_channel
    jq '.formerAddresses = ["alice@old.amp.example.com"]' "$A/registrations/$PROV.json" > "$A/r.tmp" && mv "$A/r.tmp" "$A/registrations/$PROV.json"
    run say "$A" "$BOB" "Plain" "leak me" --from alice@old.amp.example.com
    [ "$status" -ne 0 ] && [[ "$output" == *"Send with --from $ALICE"* ]] || { echo "$output"; false; }
}

@test "channels: a declined ask is over for the asked agent and leaves plaintext as it was" {
    enc "$A" ask "$BOB"
    run enc "$B" end "$ALICE"
    [ "$status" -eq 0 ] && [[ "$output" != *"Nothing goes"* ]] || { echo "$output"; false; }
    run say "$B" "$ALICE" "Plain" "no thanks"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "channels: an agent that never runs amp-fetch learns of a channel from its inbox and from the notice" {
    edit '.person = true'
    enc "$A" ask "$BOB"
    edit --arg a "$ALICE" '.channels[0].agreed = [$a]'
    enc "$B" accept "$ALICE"
    edit --arg a "$ALICE" --arg b "$BOB" '.channels[0].agreed = [$a, $b]'
    editch "$B" '.providers = {}'
    as "$B" bash "${SCRIPTS_DIR}/amp-inbox.sh"
    [ "$(jq -r '.channels[0].accept.from' "$STATE")" = "$BOB" ]

    d="$A/messages/inbox/_provider_testorg_amp_example_com"; mkdir -p "$d"
    jq -n --arg to "$ALICE" '{envelope: {id: "msg_1700000000_notice1", from: "_provider@testorg.amp.example.com", to: $to, subject: "Encryption channel", priority: "normal", timestamp: "2026-12-27T08:00:00Z"},
        payload: {type: "system", message: "A channel changed", context: {provider: "amp.example.com", amp_notice: "channel"}}, local: {status: "unread"}}' > "$d/msg_1700000000_notice1.json"
    [ "$(jq '[.pairs[].active // empty] | length' "$A/e2e/channels.json")" = "0" ]
    as "$A" bash "${SCRIPTS_DIR}/amp-read.sh" msg_1700000000_notice1
    [ "$(jq '[.pairs[].active // empty] | length' "$A/e2e/channels.json")" = "1" ]
}
