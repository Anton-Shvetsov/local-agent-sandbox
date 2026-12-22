const net = require('node:net')
const fs = require('node:fs')
function bridge(listen, target) {
  net.createServer(client => {
    const peer = net.connect(target)
    client.on('error', () => peer.destroy())
    peer.on('error', () => client.destroy())
    client.on('close', () => peer.destroy())
    peer.on('close', () => client.destroy())
    client.pipe(peer).pipe(client)
  }).listen(listen)
}
fs.rmSync('/links/web', {force:true})
bridge('/links/web', {host:'127.0.0.1', port:3000})
const apiPort = Number(process.env.AGENT_API_PORT)
if (!Number.isInteger(apiPort) || apiPort < 1024 || apiPort > 65535 || apiPort === 3000) throw Error('Invalid AGENT_API_PORT')
bridge({host:'127.0.0.1', port:apiPort}, '/links/api')
