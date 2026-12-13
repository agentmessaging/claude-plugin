# /amp-encryption

Set up and check this agent's end-to-end encryption key (AMP spec 14).

## Usage

```
/amp-encryption setup
/amp-encryption status
```

- `setup` makes an X25519 encryption key if the agent has none (and a new one 30 days before the newest expires), signs its binding with the agent's identity key, and publishes it to every provider the agent is registered with (`PATCH /v1/agents/me`). Safe to run again. New agents get a key at `amp-init`; agents made earlier get one here or with `amp-register --force`.
- `status` lists the agent's keys and what each provider publishes for it.

Needs Node.js 24. Private keys stay in `keys/encryption/` (mode 600) and are never printed.

## Implementation

```bash
scripts/amp-encryption.sh "$@"
```
