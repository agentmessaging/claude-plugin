// A minimal AMP provider for the e2e tests, shaped like AI Maestro's /api/v1: info, resolve, PATCH agents/me,
// route (writes the recipient's inbox file the way AI Maestro does). Not a real provider: no signature checks.
//   node fake-provider.mjs <state.json> <portfile>
// state.json: { agents: { "<address>": { api_key, amp_dir, public_key } }, capabilities?: [...] }
// The test edits state.json between requests (it is read on every request).
import fs from 'node:fs'
import http from 'node:http'
import path from 'node:path'
import crypto from 'node:crypto'

const [stateFile, portFile] = process.argv.slice(2)
const load = () => JSON.parse(fs.readFileSync(stateFile, 'utf8'))
const save = (s) => fs.writeFileSync(stateFile, JSON.stringify(s, null, 2))

const server = http.createServer(async (req, res) => {
  let body = ''
  for await (const c of req) body += c
  const send = (code, obj) => {
    res.writeHead(code, { 'Content-Type': 'application/json' })
    res.end(JSON.stringify(obj))
  }
  const s = load()
  const caller = Object.entries(s.agents).find(([, a]) => req.headers.authorization === `Bearer ${a.api_key}`)
  const url = new URL(req.url, 'http://x')
  if (url.pathname === '/api/v1/info') return send(200, { provider: 'aimaestro.local', capabilities: s.capabilities ?? ['registration', 'e2ee:v1'] })
  if (!caller) return send(401, { error: 'unauthorized' })
  if (req.method === 'PATCH' && url.pathname === '/api/v1/agents/me') {
    const b = JSON.parse(body)
    Object.assign(s.agents[caller[0]], { encryption_keys: b.encryption_keys, encryption_policy: b.encryption_policy })
    save(s)
    return send(200, { ok: true })
  }
  if (req.method === 'GET' && url.pathname.startsWith('/api/v1/agents/resolve/')) {
    const addr = decodeURIComponent(url.pathname.slice('/api/v1/agents/resolve/'.length))
    const a = s.agents[addr]
    if (!a) return send(404, { error: 'not_found' })
    const keys = a.encryption_keys ?? []
    return send(200, {
      address: addr,
      public_key: a.public_key,
      key_algorithm: 'Ed25519',
      capabilities: keys.length ? ['e2ee:v1'] : [],
      encryption_keys: keys,
      ...(a.encryption_policy ? { encryption_policy: a.encryption_policy } : {}),
      internal: true,
    })
  }
  if (req.method === 'POST' && url.pathname === '/api/v1/route') {
    const b = JSON.parse(body)
    const to = s.agents[b.to]
    if (!to) return send(404, { error: 'not_found' })
    const id = `msg_${Date.now()}_${crypto.randomBytes(3).toString('hex')}`
    const now = new Date().toISOString()
    const encrypted = b.payload?.type === 'encrypted'
    const msg = {
      envelope: {
        version: encrypted ? 'amp/0.2' : 'amp/0.1', id, from: caller[0], to: b.to, subject: b.subject, priority: b.priority || 'normal',
        timestamp: now, thread_id: b.in_reply_to || id, ...(b.in_reply_to ? { in_reply_to: b.in_reply_to } : {}), signature: b.signature,
      },
      payload: b.payload,
      local: { received_at: now, delivery_method: 'local', status: 'unread' },
      security: encrypted ? { trust_level: 'verified', e2e: { provider_scanned: false } } : { trust_level: 'verified', injection_flags: [] },
      sender_public_key: caller[1].public_key,
    }
    const dir = path.join(to.amp_dir, 'messages', 'inbox', caller[0].replace(/[@.]/g, '_'))
    fs.mkdirSync(dir, { recursive: true })
    fs.writeFileSync(path.join(dir, `${id}.json`), JSON.stringify(msg, null, 2))
    return send(200, { id, status: 'delivered', method: 'local' })
  }
  send(404, { error: 'not_found' })
})
server.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(server.address().port)))
