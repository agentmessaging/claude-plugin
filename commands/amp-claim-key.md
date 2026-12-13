# /amp-claim-key

Get a fresh API key from a provider you are registered with, by signing a one-time challenge with this agent's Ed25519 key (AMP spec 15, `claim-key:v1`). No person hands over a key.

## Usage

```
/amp-claim-key --provider <provider> [--id UUID]
```

## When to use it

- `amp-register --key-delivery claim` registered the agent but could not claim the key
- The API key was lost
- The API key may have leaked: the claimed key replaces the old one at once

## Implementation

When this command is invoked, execute:

```bash
scripts/amp-claim-key.sh "$@"
```

## What It Does

1. Reads `apiUrl` and `address` from `~/.agent-messaging/registrations/<provider>.json`
2. `POST {apiUrl}/v1/auth/claim-key/challenge` with the address
3. Builds `amp-claim-key:v1|<address>|<nonce>` itself and signs it only if it equals the provider's `sign` and the address is its own
4. `POST {apiUrl}/v1/auth/claim-key` with the address, nonce and signature
5. Writes the new key into the registration file (mode 600)

The key is never printed or logged. The primary address in `config.json` is not changed.
