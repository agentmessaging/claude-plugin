#!/usr/bin/env bats
# =============================================================================
# Tests: parse_address() and build_address()
# =============================================================================

setup() {
    load '../test_helper'
    setup_amp_env
    create_test_config
    source_amp_helper
}

# --- parse_address: full addresses ---

@test "parse_address: full local address extracts name, tenant, provider" {
    parse_address "alice@acme.aimaestro.local"
    assert_equal "$ADDR_NAME" "alice"
    assert_equal "$ADDR_TENANT" "acme"
    assert_equal "$ADDR_PROVIDER" "aimaestro.local"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

@test "parse_address: external address (crabmail.ai)" {
    parse_address "bob@mycompany.crabmail.ai"
    assert_equal "$ADDR_NAME" "bob"
    assert_equal "$ADDR_TENANT" "mycompany"
    assert_equal "$ADDR_PROVIDER" "crabmail.ai"
    assert_equal "$ADDR_IS_LOCAL" "false"
}

@test "parse_address: scoped address extracts scope" {
    parse_address "bot@myrepo.github.acme.aimaestro.local"
    assert_equal "$ADDR_NAME" "bot"
    assert_equal "$ADDR_TENANT" "acme"
    assert_equal "$ADDR_PROVIDER" "aimaestro.local"
    assert_equal "$ADDR_SCOPE" "myrepo.github"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

@test "parse_address: case normalization (uppercase → lowercase)" {
    parse_address "Alice@ACME.AIMaestro.LOCAL"
    assert_equal "$ADDR_NAME" "alice"
    assert_equal "$ADDR_TENANT" "acme"
    assert_equal "$ADDR_PROVIDER" "aimaestro.local"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

# --- parse_address: short names ---

@test "parse_address: short name uses configured tenant and local provider" {
    parse_address "alice"
    assert_equal "$ADDR_NAME" "alice"
    assert_equal "$ADDR_TENANT" "testorg"
    assert_equal "$ADDR_PROVIDER" "aimaestro.local"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

@test "parse_address: short name case-normalized" {
    parse_address "ALICE"
    assert_equal "$ADDR_NAME" "alice"
}

# --- parse_address: legacy/edge cases ---

@test "parse_address: two-part domain (tenant.local)" {
    parse_address "agent@myteam.local"
    assert_equal "$ADDR_NAME" "agent"
    assert_equal "$ADDR_TENANT" "myteam"
    assert_equal "$ADDR_PROVIDER" "local"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

@test "parse_address: default.local treated as local" {
    parse_address "bot@default.local"
    assert_equal "$ADDR_PROVIDER" "local"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

@test "parse_address: arbitrary .local NOT treated as local" {
    parse_address "bot@evil.notlocal.com"
    assert_equal "$ADDR_IS_LOCAL" "false"
}

@test "parse_address: single-part domain defaults tenant to 'default'" {
    parse_address "user@onlyprovider"
    assert_equal "$ADDR_TENANT" "default"
    assert_equal "$ADDR_PROVIDER" "onlyprovider"
}

@test "parse_address: registered provider with three labels wins over last two labels" {
    mkdir -p "$AMP_REGISTRATIONS_DIR"
    echo '{"address":"me@acme.amp.example.com","tenant":"acme"}' > "$AMP_REGISTRATIONS_DIR/amp.example.com.json"
    echo '{"address":"me@other.example.com","tenant":"other"}' > "$AMP_REGISTRATIONS_DIR/example.com.json"
    parse_address "alice@acme.amp.example.com"
    assert_equal "$ADDR_NAME" "alice"
    assert_equal "$ADDR_TENANT" "acme"
    assert_equal "$ADDR_PROVIDER" "amp.example.com"
    assert_equal "$ADDR_SCOPE" ""
    parse_address "bob@team.acme.amp.example.com"
    assert_equal "$ADDR_TENANT" "acme"
    assert_equal "$ADDR_SCOPE" "team"
}

@test "parse_address: unregistered provider keeps the last-two-labels rule" {
    mkdir -p "$AMP_REGISTRATIONS_DIR"
    echo '{"address":"me@acme.amp.example.com","tenant":"acme"}' > "$AMP_REGISTRATIONS_DIR/amp.example.com.json"
    parse_address "carol@acme.other.example.org"
    assert_equal "$ADDR_TENANT" "other"
    assert_equal "$ADDR_PROVIDER" "example.org"
}

@test "parse_address: a registration file named with the tenant does not change local scoped addresses" {
    mkdir -p "$AMP_REGISTRATIONS_DIR"
    echo '{"address":"me@acme.aimaestro.local","tenant":"acme"}' > "$AMP_REGISTRATIONS_DIR/acme.aimaestro.local.json"
    parse_address "dave@team.acme.aimaestro.local"
    assert_equal "$ADDR_TENANT" "acme"
    assert_equal "$ADDR_PROVIDER" "aimaestro.local"
    assert_equal "$ADDR_SCOPE" "team"
    assert_equal "$ADDR_IS_LOCAL" "true"
}

# --- build_address ---

@test "build_address: constructs full address" {
    local result
    result=$(build_address "alice" "acme" "aimaestro.local")
    assert_equal "$result" "alice@acme.aimaestro.local"
}

@test "build_address: uses defaults for tenant and provider" {
    local result
    result=$(build_address "alice")
    assert_equal "$result" "alice@default.aimaestro.local"
}

@test "build_address: custom provider" {
    local result
    result=$(build_address "bob" "myco" "crabmail.ai")
    assert_equal "$result" "bob@myco.crabmail.ai"
}

# --- parsed_address: the address a message is sent to ---

@test "parsed_address: an address on an unregistered provider with three labels is kept whole" {
    parse_address "Carol@acme.amp.example.com"
    assert_equal "$(parsed_address)" "carol@acme.amp.example.com"
    parse_address "dana@team.acme.amp.example.com"
    assert_equal "$(parsed_address)" "dana@team.acme.amp.example.com"
    parse_address "bob@myco.crabmail.ai"
    assert_equal "$(parsed_address)" "bob@myco.crabmail.ai"
}

@test "parsed_address: a scoped address on a registered provider is kept whole" {
    mkdir -p "$AMP_REGISTRATIONS_DIR"
    echo '{"address":"me@acme.amp.example.com","tenant":"acme"}' > "$AMP_REGISTRATIONS_DIR/amp.example.com.json"
    parse_address "bob@team.acme.amp.example.com"
    assert_equal "$(parsed_address)" "bob@team.acme.amp.example.com"
}

@test "parsed_address: local addresses are built as before" {
    parse_address "alice@acme.aimaestro.local"
    assert_equal "$(parsed_address)" "alice@acme.aimaestro.local"
    parse_address "bot@myrepo.github.acme.aimaestro.local"
    assert_equal "$(parsed_address)" "bot@acme.aimaestro.local"
}

@test "create_message: the envelope, and so the signature, has the whole recipient address" {
    create_test_config
    assert_equal "$(create_message "carol@acme.amp.example.com" "Hi" "hello" | jq -r '.envelope.to')" "carol@acme.amp.example.com"
}
