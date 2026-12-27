// A small AMP provider with encryption channels (AMP 14.18) for the tests: info, resolve per caller, agents/me,
// agents/me/channels, route, messages/pending. It checks statement signatures with its own code, not with the SDK.
//   node channel-provider.mjs <state.json> <portfile>
// state.json: { agents: { "<address>": { api_key, public_key } }, channels: [], pending: [], person?: true,
//   date?: "<fixed Date header>", accept_plaintext?: true, off?: true }. As in a test for some agents only, /info does not name channels. Read on every request, so a test can edit it in between.
import fs from 'node:fs'
import http from 'node:http'
import crypto from 'node:crypto'

const [stateFile, portFile] = process.argv.slice(2)
const load = () => JSON.parse(fs.readFileSync(stateFile, 'utf8'))
const save = (s) => {
  fs.writeFileSync(stateFile + '.t', JSON.stringify(s, null, 2))
  fs.renameSync(stateFile + '.t', stateFile)
}
const input = ({ signature: _, ...f }) => 'amp-e2e-channel-v1\n' + JSON.stringify(Object.fromEntries(Object.keys(f).sort().map((k) => [k, f[k]])))
const verify = (st, pem) => crypto.verify(null, Buffer.from(input(st)), pem, Buffer.from(st.signature, 'base64'))

const server = http.createServer(async (req, res) => {
  let body = ''
  for await (const c of req) body += c
  const s = load()
  const send = (code, obj) => {
    res.writeHead(code, { 'Content-Type': 'application/json', ...(s.date ? { Date: s.date } : {}) })
    res.end(JSON.stringify(obj))
  }
  const url = new URL(req.url, 'http://x')
  const p = url.pathname.replace('/v1', '')
  if (p === '/info') return send(200, { provider: 'amp.example.com', capabilities: [] })
  const me = Object.keys(s.agents).find((a) => req.headers.authorization === `Bearer ${s.agents[a].api_key}`)
  if (!me) return send(401, { error: 'unauthorized' })
  const of = (a, b) => (c) => [c.ask.from, c.ask.to].includes(a) && [c.ask.from, c.ask.to].includes(b)
  const active = (a, b) => s.channels.find((c) => of(a, b)(c) && c.accept && !c.ended_by)
  const view = (c) => ({
    channel_id: c.ask.channel_id,
    peer: c.ask.from === me ? c.ask.to : c.ask.from,
    state: c.ended_by ? 'ended' : c.accept ? 'active' : 'asked',
    approved: !s.person || !!c.agreed?.includes(me),
    ask: c.ask,
    ...(c.accept ? { accept: c.accept } : {}),
    ...(c.end ? { end: c.end } : {}),
    ...(c.ended_by ? { ended_by: c.ended_by } : {}),
    ...(c.ended_at ? { ended_at: c.ended_at } : {}),
  })
  if (p === '/agents/me' && req.method === 'PATCH') {
    Object.assign(s.agents[me], { encryption_keys: JSON.parse(body).encryption_keys })
    save(s)
    return send(200, { ok: true })
  }
  if (p === '/agents/me') return send(200, { address: me, encryption_keys: s.agents[me].encryption_keys ?? [] })
  if (p.startsWith('/agents/resolve/')) {
    const addr = decodeURIComponent(p.slice('/agents/resolve/'.length))
    const a = s.agents[addr]
    if (!a) return send(404, { error: 'not_found' })
    const on = active(me, addr)
    return send(200, { address: addr, public_key: a.public_key, key_algorithm: 'Ed25519', capabilities: on ? ['e2ee:v1'] : [], ...(on ? { encryption_keys: a.encryption_keys } : {}), encryption_policy: { mode: on ? 'required' : 'none', scope: 'always' } })
  }
  if (p === '/agents/me/channels' && s.off) return send(404, { error: 'not_found' })
  if (p === '/agents/me/channels' && req.method === 'GET') {
    // One per page, so the client must follow the cursor
    const mine = s.channels.filter((c) => c.ask.from === me || (c.ask.to === me && (!s.person || c.agreed?.includes(c.ask.from))))
    const at = Number(url.searchParams.get('cursor') || 0)
    return send(200, { channels: mine.slice(at, at + 1).map(view), has_more: at + 1 < mine.length, ...(at + 1 < mine.length ? { cursor: String(at + 1) } : {}) })
  }
  if (p === '/agents/me/channels') {
    const st = JSON.parse(body).statement
    if (st.from !== me || !verify(st, s.agents[me].public_key)) return send(422, { error: 'channel_statement_invalid', details: { reason: 'signature_invalid' } })
    const c = s.channels.find((x) => x.ask.channel_id === st.channel_id)
    if (st.action === 'ask') {
      if (s.channels.some((x) => of(st.from, st.to)(x) && !x.ended_by)) return send(409, { error: 'channel_exists', message: 'the pair has an open channel' })
      s.channels.push({ ask: st, agreed: [] })
      save(s)
      return send(201, view(s.channels.at(-1)))
    }
    if (!c) return send(404, { error: 'channel_not_found' })
    if (st.ask_sha256 !== crypto.createHash('sha256').update(input(c.ask)).digest('base64')) return send(422, { error: 'channel_statement_invalid', details: { reason: 'ask_mismatch' } })
    if (st.action === 'accept') {
      if (s.person && !c.agreed.includes(me)) return send(403, { error: 'person_approval_required' })
      c.accept = st
    } else Object.assign(c, { end: st, ended_by: 'agent' })
    save(s)
    return send(200, view(c))
  }
  if (p === '/route') {
    const b = JSON.parse(body)
    const from = b.from ?? me
    const encrypted = b.payload?.type === 'encrypted'
    const on = active(from, b.to)
    if (on && !encrypted && !s.accept_plaintext) return send(403, { error: 'encryption_required' })
    if (!on && encrypted) return send(403, { error: 'encryption_not_allowed' })
    const id = `msg_${Date.now()}_${crypto.randomBytes(3).toString('hex')}`
    s.pending.push({ envelope: { version: encrypted ? 'amp/0.2' : 'amp/0.1', id, from, to: b.to, subject: b.subject, priority: b.priority || 'normal', timestamp: new Date().toISOString(), thread_id: id, signature: b.signature }, payload: b.payload })
    save(s)
    return send(200, { id, status: 'queued' })
  }
  if (p === '/messages/pending' && req.method === 'GET') return send(200, { messages: s.pending.filter((m) => m.envelope.to === me) })
  if (p.startsWith('/messages/') || req.method === 'DELETE') {
    s.pending = s.pending.filter((m) => m.envelope.to !== me)
    save(s)
    return send(200, { acknowledged: true })
  }
  send(404, { error: 'not_found' })
})
server.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(server.address().port)))
