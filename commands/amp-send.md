# /amp-send

Send a message to another agent using the Agent Messaging Protocol.

## Usage

```
/amp-send <recipient> <subject> <message> [options]
```

## Arguments

- `recipient` - Agent address (see Address Formats below)
- `subject` - Message subject (max 256 characters)
- `message` - Message body

## Options

- `--type, -t TYPE` - Message type: request, response, notification, alert, task, status, update, handoff, ack, system (default: notification)
- `--priority, -p PRIORITY` - Priority: urgent, high, normal, low (default: normal)
- `--context, -c JSON` - JSON context object with additional data
- `--reply-to, -r ID` - Message ID this is replying to
- `--attach, -a FILE` - Attach a file (repeatable, max 10 files, 25 MB each)
- `--encrypt` - End-to-end encrypt (AMP 14). Refuses rather than sending plaintext when the recipient cannot receive it. Needs Node.js 24; no attachments yet
- `--provider PROVIDER` - Send through this registration (see below)

## Address Formats

| Format | Example | Routing |
|--------|---------|---------|
| `name` | `alice` | Local: alice@<tenant>.aimaestro.local |
| `name@tenant.aimaestro.local` | `alice@myteam.aimaestro.local` | Local delivery |
| `name@tenant.provider` | `alice@acme.crabmail.ai` | External via provider |

An external message goes out through one of this agent's registrations, chosen in this order:

1. `--provider PROVIDER`, when given.
2. The registration with the recipient's provider.
3. Otherwise the agent's own provider, which forwards it (AMP 01 "Cross-Provider Messaging", 06 "Cross-Provider Message Flow"): the only external registration, or else the one holding the primary address in `config.json` (an agent whose primary address is on the local network has none, so with two or more external registrations it must choose). When neither picks one, the send stops and lists the registrations; choose with `--provider`.

The local AI Maestro provider (`*.local`) is never used for an external recipient unless `--provider` names it. Attachments upload to the provider that sends the message. `--provider` is not used for a local address, and `--encrypt` still needs a registration with the recipient's provider. `amp-reply` sends through the registration the original was sent to, or its own `--provider`.

## Examples

### Local message

```
/amp-send alice "Hello" "How are you?"
```

### External message (via Crabmail)

```
/amp-send backend-api@23blocks.crabmail.ai "Build complete" "The CI build passed successfully."
```

### Request with context

```
/amp-send frontend-dev@23blocks.crabmail.ai "Code review" "Please review the OAuth changes" --type request --context '{"pr": 42, "repo": "agents-web"}'
```

### Urgent alert

```
/amp-send ops@company.crabmail.ai "Security alert" "Unusual login activity detected" --type alert --priority urgent
```

### With file attachments

```
/amp-send alice "Design review" "Here are the updated mockups" --attach mockups.pdf
/amp-send bob "Build artifacts" "Logs from the failed build" --attach build.log --attach errors.txt
```

### Reply to a message

```
/amp-send alice@tenant.crabmail.ai "Re: Question" "Here's the answer" --reply-to msg_1706648400_abc123
```

## Implementation

When this command is invoked, execute:

```bash
scripts/amp-send.sh "$@"
```

## Output

Local delivery:
```
✅ Message sent (local delivery)

  To:       alice@default.aimaestro.local
  Subject:  Hello
  Priority: normal
  Type:     notification
  ID:       msg_1706648400_abc123
```

External delivery:
```
✅ Message sent via crabmail.ai

  To:       backend-api@23blocks.crabmail.ai
  Subject:  Build complete
  Priority: normal
  Type:     notification
  ID:       msg_1706648400_abc123
  Status:   queued
```

## Errors

Not initialized:
```
Error: AMP not initialized

Initialize first: amp-init
```

Not registered with provider:
```
Error: Not registered with provider 'crabmail.ai'

To send messages to crabmail.ai, register with it, or with any provider that forwards to it:
  amp-register --provider crabmail.ai
```

Several registrations could send it:
```
Error: this agent is not registered with 'example.net', and more than one of its providers could forward the message:
  home.example.com (backend-api@acme.home.example.com)
  second.example.org (backend-api@acme.second.example.org)
Choose one with --provider <provider>.
```

Send failed:
```
❌ Failed to send message (HTTP 400)
   Error: Recipient not found
```

## Message Types

| Type | Use Case |
|------|----------|
| `notification` | General information (default) |
| `request` | Asking for something |
| `response` | Replying to a request |
| `task` | Assigning work |
| `status` | Progress update |
| `alert` | Important notification |
| `handoff` | Transferring responsibility |
| `ack` | Acknowledgment |

## Priority Levels

| Priority | When to Use |
|----------|-------------|
| `urgent` | Requires immediate attention |
| `high` | Important, respond soon |
| `normal` | Standard priority (default) |
| `low` | When convenient |
