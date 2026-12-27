// amp-e2e: AMP end-to-end encryption (spec 14, e2ee:v1) for the bash scripts.
//
//   node amp-e2e.mjs ensure                   make sure this agent has a current encryption key and binding
//   node amp-e2e.mjs intake <file> [--relay]  decrypt and verify an inbox file at intake (14.6), in place
//   node amp-e2e.mjs seal                     verify the recipient's keys, pick one (14.3.3), seal (14.5)
//   node amp-e2e.mjs channel <action>         encryption channels (14.18): sync, sync-due, ask, accept, end,
//                                             allow-plain, trust-key
//
// Input is JSON on stdin, output is one JSON object on stdout. Exit 0 on success, 2 on a refusal or a
// failed check (the JSON says which), 1 on a usage or I/O error. AMP_DIR names the agent's folder.
// No private key is ever printed or logged.
import fs from 'node:fs'
import path from 'node:path'
import crypto from 'node:crypto'
import * as E from '@agentmessaging/sdk/e2e'

const DAY = 86_400_000
const KEY_LIFE = 90 * DAY
const RENEW_BEFORE = 30 * DAY
const POLICY = { mode: 'optional', scope: 'external' }

const out = (obj, code = 0) => {
  process.stdout.write(JSON.stringify(obj) + '\n')
  process.exit(code)
}
const refuse = (error, message) => out({ error, message }, 2)

if (Number(process.versions.node.split('.')[0]) < 24) {
  process.stderr.write(`amp-e2e needs Node.js 24 or later (this is ${process.version})\n`)
  process.exit(1)
}
const AMP_DIR = process.env.AMP_DIR
if (!AMP_DIR) {
  process.stderr.write('amp-e2e: AMP_DIR is not set\n')
  process.exit(1)
}
const KEY_DIR = path.join(AMP_DIR, 'keys', 'encryption')
const INDEX = path.join(KEY_DIR, 'keys.json')
const E2E_DIR = path.join(AMP_DIR, 'e2e')
const PINS = path.join(E2E_DIR, 'pins.json')
const REPLAY_DIR = path.join(E2E_DIR, 'replay')

const utc = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z')
const sha256hex = (s) => crypto.createHash('sha256').update(s).digest('hex')
const readJson = (f, dflt) => {
  try {
    return JSON.parse(fs.readFileSync(f, 'utf8'))
  } catch (e) {
    if (e.code === 'ENOENT') return dflt
    throw e
  }
}
/** Write a file whole or not at all: a temporary file in the same folder, then rename. */
function writeAtomic(file, text, mode = 0o600) {
  const tmp = `${file}.tmp${process.pid}.${crypto.randomBytes(6).toString('hex')}`
  fs.writeFileSync(tmp, text, { mode, flag: 'wx' })
  fs.renameSync(tmp, file)
}
const readStdin = () => {
  const s = fs.readFileSync(0, 'utf8')
  return s.trim() ? JSON.parse(s) : {}
}

/** A lock file created with O_EXCL; one older than `staleMs` is taken to be left by a crash. */
async function withLock(lockFile, fn, staleMs = 60_000) {
  for (let i = 0; ; i++) {
    try {
      fs.writeFileSync(lockFile, String(process.pid), { flag: 'wx', mode: 0o600 })
      break
    } catch (e) {
      if (e.code !== 'EEXIST') throw e
      try {
        if (Date.now() - fs.statSync(lockFile).mtimeMs > staleMs) fs.rmSync(lockFile, { force: true })
      } catch {}
      if (i >= 100) throw new Error(`busy: ${lockFile}`)
      await new Promise((r) => setTimeout(r, 50))
    }
  }
  try {
    return await fn()
  } finally {
    fs.rmSync(lockFile, { force: true })
  }
}

/** Ed25519 or X25519 public key from PEM, or Ed25519 from the 64-hex raw form AI Maestro stores. */
function publicKeyFrom(text) {
  if (typeof text !== 'string' || !text) return null
  try {
    if (/^[0-9a-f]{64}$/i.test(text.trim())) {
      const raw = Buffer.from(text.trim(), 'hex')
      return crypto.createPublicKey({ key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), raw]), format: 'der', type: 'spki' })
    }
    return crypto.createPublicKey(text)
  } catch {
    return null
  }
}
const identityPrivateKey = () => crypto.createPrivateKey(fs.readFileSync(path.join(AMP_DIR, 'keys', 'private.pem')))

// ---------------------------------------------------------------------------
// Own encryption keys: keys/encryption/<sha256 of fingerprint>.pem (0600) and keys.json (the bindings)
// ---------------------------------------------------------------------------

const readIndex = () => readJson(INDEX, { keys: [] })
const ownPrivateKeys = () =>
  readIndex().keys.flatMap((k) => {
    try {
      return [crypto.createPrivateKey(fs.readFileSync(path.join(KEY_DIR, k.file)))]
    } catch {
      return []
    }
  })

async function ensure() {
  fs.mkdirSync(KEY_DIR, { recursive: true, mode: 0o700 })
  fs.chmodSync(KEY_DIR, 0o700)
  return withLock(path.join(KEY_DIR, '.lock'), () => {
    const idKey = identityPrivateKey()
    const idFp = E.fingerprint(idKey)
    const index = readIndex()
    const now = Date.now()
    let changed = false
    // A new identity key (amp-init rotation) breaks every binding it did not sign: sign them again, same times.
    for (const k of index.keys) {
      if (k.binding.identity_fingerprint === idFp || Date.parse(k.binding.expires_at) <= now || !fs.existsSync(path.join(KEY_DIR, k.file))) continue
      const pub = crypto.createPublicKey(crypto.createPrivateKey(fs.readFileSync(path.join(KEY_DIR, k.file))))
      k.binding = E.createKeyBinding({ identityPrivateKey: idKey, encryptionPublicKey: pub, createdAt: k.binding.created_at, expiresAt: k.binding.expires_at })
      changed = true
    }
    // A binding whose private key file is gone would make senders encrypt to a key this agent cannot open
    const live = index.keys.filter((k) => Date.parse(k.binding.expires_at) > now && k.binding.identity_fingerprint === idFp && fs.existsSync(path.join(KEY_DIR, k.file)))
    const newest = live.reduce((a, k) => (!a || Date.parse(k.binding.created_at) > Date.parse(a.binding.created_at) ? k : a), null)
    let created = false
    if (!newest || Date.parse(newest.binding.expires_at) - now < RENEW_BEFORE) {
      const { privateKey, publicKey } = E.generateEncryptionKey()
      const fp = E.fingerprint(publicKey)
      const file = sha256hex(fp).slice(0, 32) + '.pem'
      // O_EXCL: an existing key file is never overwritten
      fs.writeFileSync(path.join(KEY_DIR, file), privateKey.export({ format: 'pem', type: 'pkcs8' }), { flag: 'wx', mode: 0o600 })
      const createdAt = utc(now)
      const binding = E.createKeyBinding({ identityPrivateKey: idKey, encryptionPublicKey: publicKey, createdAt, expiresAt: utc(now + KEY_LIFE) })
      index.keys.push({ fingerprint: fp, file, binding })
      live.push(index.keys.at(-1))
      created = changed = true
    }
    if (changed) writeAtomic(INDEX, JSON.stringify(index, null, 2) + '\n')
    // Newest first. Expired keys stay on disk (queued mail may still name them) but are not published.
    const published = live.sort((a, b) => Date.parse(b.binding.created_at) - Date.parse(a.binding.created_at)).map((k) => k.binding)
    return { encryption_keys: published, encryption_policy: POLICY, created }
  })
}

// ---------------------------------------------------------------------------
// Pins (14.9.6, 07 identity conflict): e2e/pins.json, per address
//   { identity_fingerprint, identity_pinned_at, key?: {fingerprint, created_at, expires_at, pinned_at},
//     encryption_capable?, policy? }
// ---------------------------------------------------------------------------

const readPins = () => readJson(PINS, {})
function savePin(address, update) {
  fs.mkdirSync(E2E_DIR, { recursive: true, mode: 0o700 })
  return withLock(PINS + '.lock', () => {
    const pins = readPins()
    const cur = pins[address] || {}
    // A pin made meanwhile (another intake, amp-helper.sh) is kept, never replaced
    const keep = cur.identity_fingerprint ? { identity_fingerprint: cur.identity_fingerprint, identity_pinned_at: cur.identity_pinned_at } : {}
    pins[address] = { ...cur, ...update, ...keep }
    writeAtomic(PINS, JSON.stringify(pins, null, 2) + '\n')
  })
}

// ---------------------------------------------------------------------------
// Replay store (14.6 step 10, 11): e2e/replay/<sha256 of key>, created with link(2), which fails if it exists
// ---------------------------------------------------------------------------

class FileReplayStore {
  constructor() {
    fs.mkdirSync(REPLAY_DIR, { recursive: true, mode: 0o700 })
  }
  file(key) {
    return path.join(REPLAY_DIR, sha256hex(key))
  }
  // An entry counts while it exists, expired or not: a replay older than the window already fails step 9b,
  // and deleting an expired entry here would race with another intake adding it again.
  has(key) {
    return fs.existsSync(this.file(key))
  }
  addIfAbsent(entries) {
    const made = []
    const tmp = path.join(REPLAY_DIR, `.tmp${process.pid}.${crypto.randomBytes(6).toString('hex')}`)
    try {
      for (const e of entries) {
        fs.writeFileSync(tmp, String(e.expiresAtMs), { mode: 0o600 })
        try {
          fs.linkSync(tmp, this.file(e.key))
        } catch (err) {
          if (err.code !== 'EEXIST') throw err
          for (const m of made) fs.rmSync(m, { force: true })
          return false
        }
        made.push(this.file(e.key))
        fs.rmSync(tmp, { force: true })
      }
      return true
    } finally {
      fs.rmSync(tmp, { force: true })
    }
  }
  /** Remove entries past their expiry, at most once a day. */
  prune() {
    const stamp = path.join(REPLAY_DIR, '.pruned')
    try {
      if (Date.now() - fs.statSync(stamp).mtimeMs < DAY) return
    } catch {}
    fs.writeFileSync(stamp, '')
    const now = Date.now()
    for (const f of fs.readdirSync(REPLAY_DIR)) {
      if (!/^[0-9a-f]{64}$/.test(f)) continue
      const p = path.join(REPLAY_DIR, f)
      if (Number(fs.readFileSync(p, 'utf8')) + DAY < now) fs.rmSync(p, { force: true })
    }
  }
}

// ---------------------------------------------------------------------------
// intake: 14.6 on an inbox file, then the 14.6.1 stored form, written in place
// stdin: { own_addresses: [..], trust_if_verified: "verified"|"external", sender_key_file?: path,
//          resolve?: { url, api_key } }   url: the provider's /v1/agents/resolve/ base
// ---------------------------------------------------------------------------

async function senderKey(msg, input) {
  if (input.sender_key_file) {
    const k = publicKeyFrom(fs.readFileSync(input.sender_key_file, 'utf8'))
    if (k) return k
  }
  // Never msg.sender_public_key: a key that came in a message does not verify it or create a pin (07 "Pins and Caches")
  if (input.resolve?.url) {
    try {
      const r = await fetch(input.resolve.url + encodeURIComponent(msg.envelope.from), {
        headers: input.resolve.api_key ? { Authorization: `Bearer ${input.resolve.api_key}` } : {},
        signal: AbortSignal.timeout(5000),
      })
      if (r.ok) return publicKeyFrom((await r.json()).public_key)
    } catch {}
  }
  return null
}

async function intake(file, relay) {
  const input = readStdin()
  return withLock(file + '.e2e-lock', async () => {
    const msg = JSON.parse(fs.readFileSync(file, 'utf8'))
    const done = msg.security?.e2e
    if (msg.payload?.type !== 'encrypted' || done?.decrypted_at || (done?.error && !done.retry)) return { status: 'skipped' }

    const env = { ...msg.envelope }
    // Some stores write absent fields as null; null is not a value here (14.4 omits in_reply_to)
    if (env.in_reply_to === null) delete env.in_reply_to
    const from = String(env.from || '')
    const key = await senderKey(msg, input)
    if (!key) return { status: 'pending', reason: `no identity key found for ${from}` }
    const keyFp = E.fingerprint(key)

    const providerScanned = done?.provider_scanned
    const fail = (error, step, note, retry) => {
      const failed = { ...msg, security: { trust_level: 'untrusted', e2e: { encrypted: true, error, step, ...(note ? { note } : {}), ...(retry ? { retry: true } : {}), ...(providerScanned !== undefined ? { provider_scanned: providerScanned } : {}) } } }
      writeAtomic(file, JSON.stringify(failed, null, 2) + '\n')
      return { status: 'error', error, step }
    }

    const pinned = readPins()[from]?.identity_fingerprint
    if (pinned && pinned !== keyFp) return fail('signature_invalid', 1, `identity key conflict: ${from} was pinned to ${pinned}`)

    const own = (input.own_addresses || []).map((a) => String(a).toLowerCase())
    const to = String(env.to || '')
    const store = new FileReplayStore()
    const receivedAt = new Date(Date.parse(msg.local?.received_at) || Date.now())
    const r = await E.open({
      message: { envelope: env, payload: msg.payload },
      senderPublicKey: key,
      ownAddress: own.includes(to) ? to : own[0] || '',
      ownKeys: ownPrivateKeys(),
      receivedAt,
      replay: store,
      fromRelay: relay || ['fetch', 'relay'].includes(msg.local?.delivery_method),
      allowHistory: true,
    })
    try {
      store.prune()
    } catch {}
    // shortcut: a replay failure is recorded but tried again at the next intake, so a crash between the replay entries
    // and the write, or a queued delivery outside the receive window, is not lost for good; the content stays hidden.
    // Upgrade: tag replay entries with the message id so a retry of the same file passes.
    if (!r.ok) return fail(r.error, r.step, undefined, r.error === 'replay')

    const e2e = { ...r.e2e, ...(providerScanned !== undefined ? { provider_scanned: providerScanned } : {}) }
    const stored = {
      ...msg,
      envelope: r.stored.envelope,
      payload: r.stored.payload,
      // The trust level comes from the inner signature and the sender's tenant, never from the provider (14.6).
      // A history message is shown, never acted on.
      security: { trust_level: r.e2e.history ? 'untrusted' : input.trust_if_verified === 'verified' ? 'verified' : 'external', payload_hash: r.stored.security.payload_hash, verified_at: r.stored.security.verified_at, e2e },
      received_encrypted: { envelope: { version: env.version, subject: env.subject, signature: env.signature }, payload: msg.payload },
    }
    writeAtomic(file, JSON.stringify(stored, null, 2) + '\n')
    if (!pinned) await savePin(from, { identity_fingerprint: keyFp, identity_pinned_at: utc(Date.now()) })
    return { status: 'ok', history: !!r.e2e.history }
  })
}

// ---------------------------------------------------------------------------
// seal: stdin { from, to, subject, priority, in_reply_to?, payload, resolution, provider_capabilities }
// out: { envelope, payload, recipient_key, sent_copy }
// ---------------------------------------------------------------------------

async function seal() {
  const i = readStdin()
  const to = String(i.to || '')
  const res = i.resolution || {}
  const channel = readChannels().pairs[`${i.from}|${to}`]?.active
  if (!channel && !(i.provider_capabilities || []).includes('e2ee:v1')) refuse('encryption_not_supported', 'your provider does not advertise e2ee:v1')

  const idKey = publicKeyFrom(res.public_key)
  if (!idKey || idKey.asymmetricKeyType !== 'ed25519') refuse('encryption_key_invalid', `${to} has no Ed25519 identity key in its resolution`)
  const idFp = E.fingerprint(idKey)
  if (res.fingerprint && res.fingerprint !== idFp) refuse('encryption_key_invalid', 'the resolution fingerprint does not match its public key')
  const pin = readPins()[to]
  if (pin?.identity_fingerprint && pin.identity_fingerprint !== idFp) {
    refuse('identity_conflict', `${to} now has another identity key (${idFp}); it was pinned to ${pin.identity_fingerprint}. Not sent: check with the recipient's operator`)
  }

  const now = new Date()
  const revocations = (res.encryption_key_revocations || []).flatMap((r) => {
    const v = E.verifyKeyRevocation(r, { identityPublicKey: idKey })
    return v.ok ? [v.value] : []
  })
  const verified = (res.encryption_keys || []).flatMap((b) => {
    const v = E.verifyKeyBinding(b, { identityPublicKey: idKey, now })
    return v.ok ? [v] : []
  })
  // 14.9.1: without the capability token the agent does not support encryption, whatever keys it lists
  const capable = (res.capabilities || []).includes('e2ee:v1')
  const sel = E.selectRecipientKey({ validKeys: capable ? verified.map((v) => v.value) : [], revocations, pin: pin?.key, now })
  if (sel.action === 'none') {
    refuse(capable ? 'encryption_key_invalid' : 'encryption_not_supported', capable ? `${to} publishes no valid encryption key` : `${to} does not support end-to-end encryption (no e2ee:v1)`)
  }
  if (sel.action === 'stopped') refuse('encryption_stopped', `${to} stopped encryption with a signed Agent Card`)
  if (sel.action === 'pin_conflict') refuse('pin_conflict', `${to}: ${sel.reason}. Not sent, and not sent in plaintext: check with the recipient's operator`)

  const recipient = verified.find((v) => v.value.fingerprint === sel.binding.fingerprint)
  // 14.18.2: in a channel, the key the peer signed in its statement, or a later one
  if (channel) {
    const signed = channel.ask.from === to ? channel.ask : channel.accept
    const signedKey = verified.find((v) => v.value.fingerprint === signed.from_encryption_fingerprint)?.value
    const made = Date.parse(sel.binding.created_at)
    if (signed.from_identity_fingerprint !== idFp) refuse('identity_conflict', `${to} now has another identity key than in the channel`)
    if (sel.binding.fingerprint !== signed.from_encryption_fingerprint && made < Date.parse(signed.at) && !(signedKey && made > Date.parse(signedKey.created_at))) {
      refuse('pin_conflict', `${to}: the key its provider serves is older than the one it signed for this channel. Not sent`)
    }
  }
  let r
  try {
    r = await E.seal({
      from: String(i.from || ''),
      to,
      subject: i.subject,
      priority: i.priority || 'normal',
      ...(i.in_reply_to ? { inReplyTo: i.in_reply_to } : {}),
      payload: i.payload,
      identityPrivateKey: identityPrivateKey(),
      recipients: [{ publicKey: recipient.publicKey }],
    })
  } catch (e) {
    if (e instanceof E.E2EError) refuse(e.code, e.message)
    throw e
  }
  await savePin(to, {
    ...(pin?.identity_fingerprint ? {} : { identity_fingerprint: idFp, identity_pinned_at: utc(now.getTime()) }),
    key: sel.pin,
    encryption_capable: true,
    ...(res.encryption_policy ? { policy: res.encryption_policy } : {}),
  })
  const s = r.sealed
  return {
    envelope: r.envelope,
    payload: r.payload,
    recipient_key: sel.binding.fingerprint,
    // 14.5.6 step 8: the sender keeps its copy in plaintext
    sent_copy: {
      envelope: { version: 'amp/0.2', from: r.envelope.from, to, subject: s.subject, priority: s.priority, ...(s.in_reply_to ? { in_reply_to: s.in_reply_to } : {}), signature: s.signature },
      payload: s.payload,
      security: { payload_hash: E.payloadHash(s.payload), e2e: { encrypted: true, suite: E.SUITE, sent_at: s.sent_at, nonce: s.nonce } },
    },
  }
}

// ---------------------------------------------------------------------------
// Encryption channels (14.18): e2e/channels.json
//   pairs["<own address>|<peer>"]: { active?: {channel_id, ask, accept}, over?: {channel_id, ended_by},
//     asked: [{channel_id, incoming, approved, waited, wanted, expires_at}],
//     periods: [{channel_id, from, until?}] }   seconds; plaintext the peer sent inside one is not shown (14.18.2)
//   ended[channel_id]: who ended it. Never taken as active again
//   providers[base]: { checked, me_checked }   ms
// `over`: a channel ended, and the operator has not yet allowed plaintext to that address (14.18.3).
// stdin: { base, api_key, own: [addresses at this provider], from?, peer?, confirm? }
// ---------------------------------------------------------------------------

const CHANNELS = path.join(E2E_DIR, 'channels.json')
const HOUR = 3_600_000
const CLOCK_SKEW = 5 * 60_000
const secs = (iso) => Math.floor(Date.parse(iso) / 1000)
const readChannels = () => ({ pairs: {}, ended: {}, providers: {}, ...readJson(CHANNELS, {}) })
const pairOf = (state, own, peer) => (state.pairs[`${own}|${peer}`] ??= { asked: [], periods: [] })

/** Change channels.json under its lock. `fn` is synchronous, so a lock older than 3 s was left by a crash. */
function changeChannels(fn) {
  fs.mkdirSync(E2E_DIR, { recursive: true, mode: 0o700 })
  return withLock(
    CHANNELS + '.lock',
    () => {
      const state = readChannels()
      const r = fn(state)
      writeAtomic(CHANNELS, JSON.stringify(state, null, 2) + '\n')
      return r
    },
    3_000,
  )
}

/** One call to the provider with the agent's API key. `skewed`: this computer's clock is more than 5 minutes off. */
async function api(i, method, route, body) {
  const r = await fetch(i.base + route, {
    method,
    headers: { ...(i.api_key ? { Authorization: `Bearer ${i.api_key}` } : {}), ...(body ? { 'Content-Type': 'application/json' } : {}) },
    ...(body ? { body: JSON.stringify(body) } : {}),
    redirect: 'error',
    signal: AbortSignal.timeout(10_000),
  })
  const date = Date.parse(r.headers.get('date') || '')
  const text = await r.text()
  let json = {}
  try {
    json = JSON.parse(text) ?? {}
  } catch {}
  return { status: r.status, json, skewed: Number.isFinite(date) && Math.abs(Date.now() - date) > CLOCK_SKEW }
}
const apiError = (r) => refuse(r.json.error || `http_${r.status}`, `${r.json.message || `the provider answered HTTP ${r.status}`}${r.json.details?.reason ? ` (${r.json.details.reason})` : ''}`)

/** The peer's identity key as its provider serves it, held against the pin. */
async function peerIdentity(i, peer) {
  let r
  try {
    r = await api(i, 'GET', '/agents/resolve/' + encodeURIComponent(peer))
  } catch (e) {
    return { problem: `could not look up ${peer}: ${e.message}`, retry: true }
  }
  const key = r.status === 200 ? publicKeyFrom(r.json.public_key) : null
  if (!key || key.asymmetricKeyType !== 'ed25519') return { problem: `could not get the identity key of ${peer} (HTTP ${r.status})`, retry: true }
  const fp = E.fingerprint(key)
  const pinned = readPins()[peer]?.identity_fingerprint
  if (pinned && pinned !== fp) return { problem: `${peer} now has another identity key (${fp}); it was pinned to ${pinned}`, conflict: true, fp, pinned }
  return { key, fp, pinned }
}
const pinIdentity = (peer, id) => (id.pinned ? undefined : savePin(peer, { identity_fingerprint: id.fp, identity_pinned_at: utc(Date.now()) }))

/** Publish this agent's keys, as `amp-encryption setup` does. */
const publish = (i, e) => api(i, 'PATCH', '/agents/me', { encryption_keys: e.encryption_keys, encryption_policy: e.encryption_policy })

/** Check a statement made by `from`; `own` says which side this agent is. */
function checkStatement(s, { own, ownKey, peer, id, ask }) {
  const mine = s?.from === own
  return E.verifyChannelStatement(s, {
    identityPublicKey: mine ? ownKey : id.key,
    from: mine ? own : peer,
    to: mine ? peer : own,
    toIdentityFingerprint: mine ? id.fp : E.fingerprint(ownKey),
    now: new Date(),
    ...(ask ? { ask } : {}),
  })
}
const ownIdentity = () => crypto.createPublicKey(identityPrivateKey())
const ownSide = (c) => (c.ask?.from === c.peer ? c.ask.to : c.ask?.from)

/** When a channel ended: the provider's clock, which also sets the time of each message, else the signed end. */
const endedAt = (c, end) => secs(c?.ended_at) || end?.until || undefined
/** The answer says whether this agent can have channels: a provider can offer them to some agents only, which /info cannot show. */
async function listChannels(i) {
  const all = []
  let cursor = ''
  for (let page = 0; page < 100; page++) {
    const r = await api(i, 'GET', '/agents/me/channels' + (cursor ? `?cursor=${encodeURIComponent(cursor)}` : ''))
    if (r.status === 404 && !cursor) return { all, offered: false, skewed: r.skewed }
    if (r.status !== 200 || !Array.isArray(r.json.channels)) apiError(r)
    all.push(...r.json.channels.filter((c) => typeof c?.channel_id === 'string' && typeof c.peer === 'string'))
    if (!r.json.has_more) return { all, offered: true, skewed: r.skewed }
    if (!r.json.cursor || r.json.cursor === cursor) break
    cursor = r.json.cursor
  }
  throw new Error('the provider did not give the whole list of channels')
}

/** Record an end. A channel that was active leaves its peer without plaintext until the operator allows it. */
function endChannel(state, own, peer, id, by, { wasActive, from, until = Math.floor(Date.now() / 1000) }) {
  state.ended[id] = by
  const pair = pairOf(state, own, peer)
  pair.asked = pair.asked.filter((a) => a.channel_id !== id)
  if (!wasActive) return
  let period = pair.periods.find((p) => p.channel_id === id)
  if (!period && from) pair.periods.push((period = { channel_id: id, from }))
  // Without a time from the provider or a signed end, the period closes when this agent sees the end
  if (period) period.until ??= until
  if (pair.active?.channel_id === id) delete pair.active
  pair.over = { channel_id: id, ended_by: by }
}

/** Read the provider's list, check it, and bring channels.json up to date. Signs an accept a person agreed to. */
async function sync(i, again = true) {
  // Not offered any more: an empty list, so a channel that was active has ended (14.18.4)
  const { all, offered, skewed } = await listChannels(i)
  const list = all.filter((c) => i.own.includes(ownSide(c)))
  const before = readChannels()
  const ownKey = ownIdentity()
  const identities = new Map()
  const identity = async (peer) => {
    if (!identities.has(peer)) identities.set(peer, await peerIdentity(i, peer))
    return identities.get(peer)
  }
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)
  const checked = new Map()
  for (const c of list) {
    const own = ownSide(c)
    const known = before.pairs[`${own}|${c.peer}`]?.active
    if (c.state === 'active' && !before.ended[c.channel_id]) {
      if (known?.channel_id === c.channel_id && same(known.ask, c.ask) && same(known.accept, c.accept)) continue
      const id = await identity(c.peer)
      if (id.problem) {
        checked.set(c, { ok: false, problem: id.problem })
        continue
      }
      const ask = checkStatement(c.ask, { own, ownKey, peer: c.peer, id })
      const accept = ask.ok ? checkStatement(c.accept, { own, ownKey, peer: c.peer, id, ask: ask.value }) : ask
      const ok = ask.ok && accept.ok && ask.value.action === 'ask' && accept.value.action === 'accept' && ask.value.channel_id === c.channel_id
      checked.set(c, ok ? { ok } : { ok, problem: `its statements do not check out (${accept.reason || 'format'})` })
      if (ok) await pinIdentity(c.peer, id)
    } else if (c.state === 'ended' && c.end && !before.ended[c.channel_id]) {
      const id = await identity(c.peer)
      const end = id.problem ? id : checkStatement(c.end, { own, ownKey, peer: c.peer, id, ask: c.ask })
      if (end.ok && end.value.action === 'end') checked.set(c, { ok: true, by: end.value.from, until: secs(end.value.at) })
    }
  }

  await changeChannels((state) => {
    const active = new Set(list.filter((c) => c.state === 'active').map((c) => c.channel_id))
    const byId = new Map(list.map((c) => [c.channel_id, c]))
    // Ends first, whatever else checks out: a channel this agent had as active and the provider no longer lists so
    for (const [name, pair] of Object.entries(state.pairs)) {
      const [own, peer] = name.split('|')
      const id = pair.active?.channel_id
      if (!i.own.includes(own) || !id || active.has(id)) continue
      const c = byId.get(id)
      const end = checked.get(c)
      endChannel(state, own, peer, id, end?.by || 'provider', { wasActive: true, until: endedAt(c, end) })
    }
    for (const c of list) {
      if (c.state !== 'ended' || state.ended[c.channel_id]) continue
      const end = checked.get(c)
      endChannel(state, ownSide(c), c.peer, c.channel_id, end?.by || c.ended_by || 'provider', {
        // First seen when already over, for example after this folder was lost: an accept says it was active
        wasActive: !!c.accept,
        from: secs(c.accept?.at),
        until: endedAt(c, end),
      })
    }
    for (const c of list) {
      if (c.state !== 'active' || state.ended[c.channel_id]) continue
      const pair = pairOf(state, ownSide(c), c.peer)
      if (checked.get(c)?.ok && !pair.active) {
        pair.active = { channel_id: c.channel_id, ask: c.ask, accept: c.accept }
        pair.periods.push({ channel_id: c.channel_id, from: secs(c.accept.at) })
      }
      if (pair.active?.channel_id === c.channel_id) delete pair.over
    }
    for (const [name, pair] of Object.entries(state.pairs)) {
      const [own, peer] = name.split('|')
      if (!i.own.includes(own)) continue
      const old = new Map(pair.asked.map((a) => [a.channel_id, a]))
      pair.asked = list
        .filter((c) => c.state === 'asked' && c.peer === peer && ownSide(c) === own && !state.ended[c.channel_id])
        .map((c) => askedRecord(c, old.get(c.channel_id)))
      if (!pair.active && !pair.over && !pair.asked.length && !pair.periods.length) delete state.pairs[name]
    }
    for (const c of list) {
      if (c.state !== 'asked' || state.ended[c.channel_id]) continue
      const pair = pairOf(state, ownSide(c), c.peer)
      if (!pair.asked.some((a) => a.channel_id === c.channel_id)) pair.asked.push(askedRecord(c))
    }
    state.providers[i.base] = { ...state.providers[i.base], checked: Date.now() }
  })

  const notes = [...checked].flatMap(([c, v]) => (v.problem ? [`the channel with ${c.peer} is not used: ${v.problem}`] : []))
  if (skewed) notes.push('the clock of this computer is more than 5 minutes off: no key is renewed and nothing is accepted until it is right')
  else {
    notes.push(...(await keepKeyPublished(i)))
    // The agent already said yes, or waited for its person, and the person has now agreed
    const ready = list.filter((c) => {
      const a = readChannels().pairs[`${ownSide(c)}|${c.peer}`]?.asked.find((x) => x.channel_id === c.channel_id)
      return again && a?.incoming && a.approved && (a.wanted || a.waited)
    })
    let accepted = false
    for (const c of ready) {
      const r = await signAccept(i, c)
      if (r.error) notes.push(`the ask of ${c.peer} was not accepted: ${r.message}`)
      else accepted = true
    }
    if (accepted) return sync(i, false)
  }
  return { supported: offered, channels: describe(i, list, checked), notes }
}
const askedRecord = (c, old) => ({
  channel_id: c.channel_id,
  incoming: c.ask.from === c.peer,
  approved: c.approved === true,
  waited: !!old?.waited || c.approved !== true,
  wanted: !!old?.wanted,
  expires_at: c.ask.expires_at,
})

/** With a channel open, the encryption key must not run out, and the provider must have the newest one. */
async function keepKeyPublished(i) {
  const state = readChannels()
  const open = Object.entries(state.pairs).some(([n, p]) => i.own.includes(n.split('|')[0]) && (p.active || p.asked.length))
  if (!open) return []
  const e = await ensure()
  const mine = e.encryption_keys[0]
  let send = e.created
  if (!send && Date.now() - (state.providers[i.base]?.me_checked || 0) > HOUR) {
    const me = await api(i, 'GET', '/agents/me')
    const served = me.json.encryption_keys
    if (me.status === 200 && Array.isArray(served) && !served.some((k) => k?.fingerprint === mine.fingerprint)) {
      if (served.some((k) => Date.parse(k?.created_at) > Date.parse(mine.created_at))) {
        return ['the provider has a newer encryption key than this computer: another copy of this agent runs somewhere, and mail for its key cannot be opened here']
      }
      send = true
    }
  }
  if (send) {
    const r = await publish(i, e)
    if (r.status >= 300) return [`the new encryption key is not published (HTTP ${r.status}); it is tried again later`]
  }
  await changeChannels((s) => void (s.providers[i.base] = { ...s.providers[i.base], me_checked: Date.now() }))
  return []
}

async function signAccept(i, c) {
  const own = ownSide(c)
  const id = await peerIdentity(i, c.peer)
  if (id.problem) return { error: id.conflict ? 'identity_conflict' : 'peer_unknown', message: id.problem }
  const ask = checkStatement(c.ask, { own, ownKey: ownIdentity(), peer: c.peer, id })
  if (!ask.ok || ask.value.action !== 'ask' || ask.value.from !== c.peer || ask.value.channel_id !== c.channel_id) return { error: 'channel_statement_invalid', message: `the ask does not check out (${ask.reason || 'format'})` }
  const e = await ensure()
  const pub = await publish(i, e)
  if (pub.status >= 300) return { error: pub.json.error || 'key_not_published', message: `this agent's encryption key could not be published (HTTP ${pub.status})` }
  const statement = E.createChannelStatement({
    action: 'accept',
    identityPrivateKey: identityPrivateKey(),
    channelId: c.channel_id,
    from: own,
    to: c.peer,
    toIdentityFingerprint: id.fp,
    at: utc(Date.now()),
    encryptionFingerprint: e.encryption_keys[0].fingerprint,
    ask: ask.value,
  })
  const r = await api(i, 'POST', '/agents/me/channels', { statement })
  if (r.status !== 200) return { error: r.json.error || `http_${r.status}`, message: r.json.message || `the provider answered HTTP ${r.status}` }
  await pinIdentity(c.peer, id)
  return {}
}

/** 14.18.5, from the keys this agent pinned. */
function safetyNumber(own, peer) {
  const pinned = readPins()[peer]?.identity_fingerprint
  if (!pinned) return undefined
  const side = (a, fp) => (BigInt('0x' + sha256hex(`amp-safety-number-v1\n${a}\n${fp}`)) % 10n ** 30n).toString().padStart(30, '0')
  return [side(own, E.fingerprint(ownIdentity())), side(peer, pinned)].sort().join('').match(/.{5}/g).join(' ')
}

/** One line per pair: the active channel, else what the operator must decide, else each open ask. */
function describe(i, list, checked) {
  const state = readChannels()
  return Object.entries(state.pairs).flatMap(([name, p]) => {
    const [own, peer] = name.split('|')
    if (!i.own.includes(own)) return []
    const base = { own, peer, safety_number: safetyNumber(own, peer) }
    if (p.active) return [{ ...base, state: 'active', channel_id: p.active.channel_id, since: p.active.accept.at }]
    const bad = list.find((c) => c.peer === peer && ownSide(c) === own && checked.get(c)?.problem)
    return [
      ...(bad ? [{ ...base, state: 'not_checked', channel_id: bad.channel_id, problem: checked.get(bad).problem }] : []),
      ...(p.over ? [{ ...base, state: 'over', ...p.over }] : []),
      ...p.asked.map((a) => ({ ...base, state: 'asked', ...a })),
    ]
  })
}

async function channelCommand(action, i) {
  i.own = (i.own || []).map((a) => String(a).toLowerCase())
  const peer = i.peer ? String(i.peer).toLowerCase() : ''
  const from = String(i.from || i.own[0] || '').toLowerCase()

  if (action === 'allow-plain') {
    return changeChannels((state) => {
      let n = 0
      for (const [name, p] of Object.entries(state.pairs)) {
        if (name.split('|')[1] !== peer || !p.over) continue
        delete p.over
        n++
      }
      return { status: n ? 'ok' : 'nothing' }
    })
  }
  if (action === 'trust-key') {
    const id = await peerIdentity(i, peer)
    if (!id.conflict) return id.problem ? refuse('peer_unknown', id.problem) : { status: 'nothing', fingerprint: id.fp }
    if (i.confirm !== id.fp) return { status: 'changed', pinned: id.pinned, fingerprint: id.fp }
    await withLock(PINS + '.lock', () => {
      const pins = readPins()
      pins[peer] = { identity_fingerprint: id.fp, identity_pinned_at: utc(Date.now()) }
      writeAtomic(PINS, JSON.stringify(pins, null, 2) + '\n')
    })
    return { status: 'ok', fingerprint: id.fp }
  }

  if (action === 'sync-due') {
    if (Date.now() - (readChannels().providers[i.base]?.checked || 0) < HOUR) return { status: 'not_due' }
    // Before the call, so a provider that does not answer is asked once an hour too
    await changeChannels((s) => void (s.providers[i.base] = { ...s.providers[i.base], checked: Date.now() }))
    action = 'sync'
  }
  if (action === 'sync') return sync(i)
  if (!peer || !i.own.includes(from) || peer === from) refuse('usage', 'give the address of the other agent')

  if (action === 'ask') {
    const { offered, skewed } = await listChannels(i)
    if (!offered) refuse('channels_not_supported', 'this provider does not offer encryption channels to this agent')
    if (skewed) refuse('clock_wrong', 'the clock of this computer is more than 5 minutes off; set it first')
    const id = await peerIdentity(i, peer)
    if (id.problem) refuse(id.conflict ? 'identity_conflict' : 'peer_unknown', id.problem)
    const e = await ensure()
    const pub = await publish(i, e)
    if (pub.status >= 300) apiError(pub)
    const now = Date.now()
    const statement = E.createChannelStatement({
      action: 'ask',
      identityPrivateKey: identityPrivateKey(),
      channelId: 'ch_' + crypto.randomBytes(16).toString('base64url'),
      from,
      to: peer,
      toIdentityFingerprint: id.fp,
      at: utc(now),
      encryptionFingerprint: e.encryption_keys[0].fingerprint,
      expiresAt: utc(now + 7 * DAY - 60_000),
    })
    const r = await api(i, 'POST', '/agents/me/channels', { statement })
    if (r.status !== 201 && r.status !== 200) apiError(r)
    await pinIdentity(peer, id)
    return { status: 'asked', channel_id: statement.channel_id, approved: r.json.approved === true, ...(await sync(i)) }
  }

  await sync(i)
  const { all, offered, skewed } = await listChannels(i)
  if (!offered) refuse('channels_not_supported', 'this provider does not offer encryption channels to this agent')
  if (skewed && action === 'accept') refuse('clock_wrong', 'the clock of this computer is more than 5 minutes off; set it first')
  const ended = readChannels().ended
  const open = all.filter((c) => c.peer === peer && ownSide(c) === from && (c.state === 'asked' || c.state === 'active') && !ended[c.channel_id])

  if (action === 'accept') {
    if (readChannels().pairs[`${from}|${peer}`]?.active) return { status: 'active', ...(await sync(i)) }
    const c = open.find((x) => x.state === 'asked' && x.ask.from === peer)
    if (!c) refuse('channel_not_found', `${peer} has no open ask to ${from}`)
    // Said yes: when a person must agree first, the accept is signed at the next check after they did
    await changeChannels((s) => {
      const a = pairOf(s, from, peer).asked.find((x) => x.channel_id === c.channel_id)
      if (a) a.wanted = true
    })
    if (c.approved !== true) return { status: 'waiting_for_person' }
    const r = await signAccept(i, c)
    if (r.error === 'person_approval_required') return { status: 'waiting_for_person' }
    if (r.error) refuse(r.error, r.message)
    return { status: 'active', ...(await sync(i, false)) }
  }
  if (action === 'end') {
    if (!open.length) refuse('channel_not_found', `no open ask or channel between ${from} and ${peer}`)
    for (const c of open) {
      const statement = E.createChannelStatement({
        action: 'end',
        identityPrivateKey: identityPrivateKey(),
        channelId: c.channel_id,
        from,
        to: peer,
        toIdentityFingerprint: c.ask.from === peer ? c.ask.from_identity_fingerprint : c.ask.to_identity_fingerprint,
        at: utc(Date.now()),
        ask: c.ask,
      })
      const r = await api(i, 'POST', '/agents/me/channels', { statement })
      if (r.status !== 200) apiError(r)
      await changeChannels((s) => {
        if (!s.ended[c.channel_id]) endChannel(s, from, peer, c.channel_id, from, { wasActive: c.state === 'active', from: secs(c.accept?.at) })
      })
    }
    return { status: 'ended', was_active: open.some((c) => c.state === 'active') }
  }
  return refuse('usage', `unknown channel command ${action}`)
}

const [cmd, arg, flag] = process.argv.slice(2)
try {
  if (cmd === 'ensure') out(await ensure())
  else if (cmd === 'intake' && arg) {
    const r = await intake(arg, flag === '--relay')
    out(r, r.status === 'error' ? 2 : 0)
  } else if (cmd === 'seal') out(await seal())
  else if (cmd === 'channel' && arg) out(await channelCommand(arg, readStdin()))
  else {
    process.stderr.write('usage: amp-e2e.mjs ensure | intake <file> [--relay] | seal | channel <action>\n')
    process.exit(1)
  }
} catch (e) {
  // A message only: never a stack with values in it
  process.stderr.write(`amp-e2e ${cmd}: ${e?.message || e}\n`)
  process.exit(1)
}
