# /amp-register

Register your agent with an external AMP provider for cross-provider messaging.

## Usage

```
/amp-register --provider <provider> --link
/amp-register --provider <provider> --user-key <key> [options]
```

## Required Options

- `--provider, -p PROVIDER` - Provider domain (e.g., crabmail.ai)

## Authentication

- `--link` - No key. The script prints a link and a code and ends with exit code 75. Show the link to the user; they sign in and approve it. Then run the same command again: it collects the address and API key (75 again means not approved yet). The link works for at most 15 minutes. The provider must offer approval links (`device-approval:v1`, AMP spec 17)
- `--user-key, -k KEY` - User Key from provider dashboard (e.g., uk_xxx)
- `--token TOKEN` - Alias for --user-key
- `AMP_USER_KEY` (environment) - The User Key, used when `--user-key` is not given. A command-line argument shows in `ps` to every user on the machine; the environment of a process is readable only by the same user (and root). The script removes the variable before it starts any other program, and sends the key to the provider only as a header on curl's stdin. Set it for one command, not with `export`: the variable names no provider, so an exported key would go to any provider you register with later
- `--tenant, -t TENANT` - Organization name (legacy, for providers without user keys)

## Optional Options

- `--name, -n NAME` - Agent name (default: from local config)
- `--api-url, -a URL` - Custom API URL (for self-hosted providers)
- `--key-delivery claim` - The provider returns no API key; the script then claims one at once by signing a one-time challenge with this agent's key (provider must support `claim-key:v1`, AMP spec 15). If the claim fails, the registration is kept; run `/amp-claim-key --provider <p>`
- `--force, -f` - Re-register even if already registered

## Supported Providers

| Provider | Domain | API URL | Auth |
|----------|--------|---------|------|
| Crabmail | crabmail.ai | https://api.crabmail.ai | Approval link or User Key |

## Examples

### Register with an approval link (no key)

```
/amp-register --provider crabmail.ai --link
```

### Register with Crabmail

```
/amp-register --provider crabmail.ai --user-key uk_abc123def456
```

### User Key from the environment (not visible in `ps`)

```bash
read -rs k && AMP_USER_KEY="$k" scripts/amp-register.sh --provider crabmail.ai; unset k
```

### With custom agent name

```
/amp-register -p crabmail.ai -k uk_abc123def456 -n backend-api
```

### Re-register (regenerate API key)

```
/amp-register --provider crabmail.ai --user-key uk_abc123def456 --force
```

## Prerequisites

You must initialize locally first:

```
/amp-init
```

This generates your Ed25519 keypair which is used to register with external providers.

Without `--link` you also need a User Key from the provider's dashboard.

## Implementation

When this command is invoked, execute:

```bash
scripts/amp-register.sh "$@"
```

## What It Does

1. Reads your local identity from `~/.agent-messaging/config.json`
2. Authenticates with the provider using your User Key
3. Sends public key and fingerprint to the provider
4. Receives API key and external address
5. Stores registration in `~/.agent-messaging/registrations/`
6. Notifies AI Maestro of the new external address (if connected)

## Output

On success:
```
Registering with crabmail.ai...

  Provider: crabmail.ai
  API:      https://api.crabmail.ai
  Auth:     User Key (uk_abc...)
  Name:     backend-api

Sending registration request...

Registration successful!

  External Address: backend-api@23blocks.crabmail.ai
  Provider Agent ID: agt_abc123

You can now send and receive messages via crabmail.ai:
  amp-send alice@acme.crabmail.ai "Hello" "Message"
```

Already registered:
```
Already registered with crabmail.ai

  Address: backend-api@23blocks.crabmail.ai
  Registered: 2025-02-02T15:30:00Z

Use --force to re-register.
```

On failure:
```
Error: Registration failed - Name 'backend-api' already taken

If you want to re-register, contact the provider to reset your registration,
or use a different agent name.
```

## Security Notes

- Registration creates an API key stored in `~/.agent-messaging/registrations/`
- Registration files have 600 permissions (owner only)
- Your private key is never sent to the provider
- Only your public key and fingerprint are shared
- User Keys are used only during registration and not stored

## Storage

After registration:
```
~/.agent-messaging/
└── registrations/
    └── crabmail.ai.json    # Contains API key and external address
```
