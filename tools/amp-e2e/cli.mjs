// amp-e2e: AMP end-to-end encryption (spec 14, e2ee:v1) for the bash scripts.
//
//   node amp-e2e.mjs ensure                   make sure this agent has a current encryption key and binding
//   node amp-e2e.mjs intake <file> [--relay]  decrypt and verify an inbox file at intake (14.6), in place
//   node amp-e2e.mjs seal                     verify the recipient's keys, pick one (14.3.3), seal (14.5)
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

/** A lock file created with O_EXCL; one older than a minute is taken to be left by a crash. */
async function withLock(lockFile, fn) {
  for (let i = 0; ; i++) {
    try {
      fs.writeFileSync(lockFile, String(process.pid), { flag: 'wx', mode: 0o600 })
      break
    } catch (e) {
      if (e.code !== 'EEXIST') throw e
      try {
        if (Date.now() - fs.statSync(lockFile).mtimeMs > 60_000) fs.rmSync(lockFile, { force: true })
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
  if (!(i.provider_capabilities || []).includes('e2ee:v1')) refuse('encryption_not_supported', 'your provider does not advertise e2ee:v1')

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

const [cmd, arg, flag] = process.argv.slice(2)
try {
  if (cmd === 'ensure') out(await ensure())
  else if (cmd === 'intake' && arg) {
    const r = await intake(arg, flag === '--relay')
    out(r, r.status === 'error' ? 2 : 0)
  } else if (cmd === 'seal') out(await seal())
  else {
    process.stderr.write('usage: amp-e2e.mjs ensure | intake <file> [--relay] | seal\n')
    process.exit(1)
  }
} catch (e) {
  // A message only: never a stack with values in it
  process.stderr.write(`amp-e2e ${cmd}: ${e?.message || e}\n`)
  process.exit(1)
}
