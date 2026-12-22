const http = require('node:http')
const net = require('node:net')
const fs = require('node:fs')
function setting(name) {
  const value = (process.env[name] || '').trim()
  if (!value) throw Error('Missing ' + name)
  return value
}
function number(name, min, max) {
  const value = Number(setting(name))
  if (!Number.isFinite(value) || value < min || value > max) throw Error('Invalid ' + name)
  return value
}
// all: model API and the app port in one container (direct route).
// api / web: split when the API side sits on an internal network (MODEL_ROUTE=tailscale),
// because Docker does not publish ports of containers on internal-only networks.
const role = process.env.RELAY_ROLE || 'all'
if (!['all','api','web'].includes(role)) throw Error('Invalid RELAY_ROLE')
if (role !== 'web') startApi()
if (role !== 'api') startWeb()

function startApi() {
const model = setting('MODEL_NAME')
const upstreamHost = setting('MODEL_HOST')
const upstreamPort = number('MODEL_PORT', 1, 65535)
const sampling = {
  thinking: {temperature: number('MODEL_TEMPERATURE', 0, 2), top_p: number('MODEL_TOP_P', 0, 1)},
  plain: {temperature: number('MODEL_TEMPERATURE_NO_THINKING', 0, 2), top_p: number('MODEL_TOP_P_NO_THINKING', 0, 1)},
  top_k: number('MODEL_TOP_K', 1, 1000),
}
// Optional plain-HTTP forward proxy (the Tailscale sidecar) between relay and model server.
const upstreamAuthority = (upstreamHost.includes(':') ? '[' + upstreamHost + ']' : upstreamHost) + ':' + upstreamPort
const proxy = process.env.MODEL_PROXY ? new URL(process.env.MODEL_PROXY) : null
if (proxy && (proxy.protocol !== 'http:' || !proxy.port)) throw Error('MODEL_PROXY must be http://host:port')
const target = proxy
  ? {hostname: proxy.hostname, port: Number(proxy.port), path: 'http://' + upstreamAuthority + '/v1/messages'}
  : {hostname: upstreamHost, port: upstreamPort, path: '/v1/messages'}
fs.rmSync('/links/api', {force:true})
http.createServer(async (req,res) => {
  const fail = code => {
    if (!res.headersSent) res.writeHead(code)
    res.end()
  }
  if (req.method !== 'POST' || req.url.split('?')[0] !== '/v1/messages') return fail(404)
  try {
    const key = fs.readFileSync('/tmp/strata','utf8').trim()
    if (!key || /\s/.test(key)) return fail(503)
    let size = 0
    const chunks = []
    for await (const chunk of req) {
      size += chunk.length
      if (size > 32*1024*1024) return fail(413)
      chunks.push(chunk)
    }
    const data = JSON.parse(Buffer.concat(chunks))
    data.model = model
    const effort = (req.headers['x-model-effort'] || 'xhigh').toLowerCase()
    if (!['low','medium','high','xhigh','max'].includes(effort)) return fail(400)
    data.output_config = {...data.output_config, effort}
    console.log('POST /v1/messages effort=' + effort)
    const thinking = data.thinking?.type !== 'disabled'
    Object.assign(data, thinking ? sampling.thinking : sampling.plain)
    data.top_k = sampling.top_k
    const body = JSON.stringify(data)
    const upstream = http.request({
      ...target, method:'POST',
      headers:{host:upstreamAuthority, authorization:'Bearer '+key, 'anthropic-version':'2023-06-01',
        'content-type':'application/json','content-length':Buffer.byteLength(body)}
    }, reply => {
      res.writeHead(reply.statusCode, {'content-type':reply.headers['content-type'] || 'application/json'})
      reply.on('error', () => res.destroy())
      const id = Date.now() + '-' + effort + '-' + require('node:crypto').randomUUID()
      const base = '/home/node/' + id
      const stream = (reply.headers['content-type'] || '').includes('text/event-stream')
      const raw = fs.createWriteStream(base + (stream ? '.sse' : '.json'), {mode:0o600})
      raw.on('error', err => console.error('Response log error', err.code))
      reply.pipe(raw)
      reply.on('aborted', () => raw.end())
      raw.on('finish', () => {
        try {
          const content = fs.readFileSync(raw.path, 'utf8')
          const events = stream ? content.split(/\r?\n/).filter(s=>s.startsWith('data:')).map(s=>{
            try { return JSON.parse(s.slice(5)) } catch { return {} }
          }) : [JSON.parse(content)]
          const notes = events.flatMap(e=>e.content || [e.delta, e.content_block])
            .map(part=>part?.thinking || '').join('')
          if (notes) fs.writeFileSync(base+'.thinking.txt', notes, {mode:0o600})
        } catch { console.warn('Partial response',id) }
      })
      reply.pipe(res)
    })
    res.on('close', () => upstream.destroy())
    upstream.on('error', () => fail(502))
    upstream.setTimeout(3600000, () => upstream.destroy())
    upstream.end(body)
  } catch { fail(400) }
}).listen('/links/api')
}

function startWeb() {
net.createServer(client => {
  const peer = net.connect('/links/web')
  client.on('error', () => peer.destroy())
  peer.on('error', () => client.destroy())
  client.on('close', () => peer.destroy())
  peer.on('close', () => client.destroy())
  client.pipe(peer).pipe(client)
}).listen(3000,'0.0.0.0')
}
