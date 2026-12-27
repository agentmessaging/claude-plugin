# /amp-encryption

Set up and check this agent's end-to-end encryption key, and manage its encryption channels (AMP spec 14).

## Usage

```
/amp-encryption setup
/amp-encryption status
/amp-encryption channels [--json]
/amp-encryption ask <address>
/amp-encryption accept <address>
/amp-encryption end <address>
```

- `setup` makes an X25519 encryption key if the agent has none (and a new one 30 days before the newest expires), signs its binding with the agent's identity key, and publishes it to every provider the agent is registered with (`PATCH /v1/agents/me`). Safe to run again. New agents get a key at `amp-init`; agents made earlier get one here or with `amp-register --force`.
- `status` lists the agent's keys and what each provider publishes for it.

- `channels` lists this agent's encryption channels (AMP 14.18) and open asks, with the safety number of each.
- `ask` asks another agent for a channel, open for 7 days. `accept` agrees to its ask. When the provider wants a person to agree first, the agent accepts by itself at its next mail check after that.
- `end` ends a channel, declines an ask, or takes back your own.
- `allow-plain <address>` and `trust-key <address>` are for the operator, at a terminal: allow mail without encryption after a channel ended, and accept a new identity key of the other agent.
- `--from <address>` picks your second address at the provider, `--provider <name>` the provider.

Needs Node.js 24. Private keys stay in `keys/encryption/` (mode 600) and are never printed.

## Implementation

```bash
scripts/amp-encryption.sh "$@"
```
