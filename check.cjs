const assert = require('node:assert/strict')
const fs = require('node:fs')
const net = require('node:net')
async function check() {
  assert.equal(process.getuid(), 1000)
  assert.deepEqual(Object.keys(require('node:os').networkInterfaces()), ['lo'])
  // Host folders Docker Desktop could expose: Windows/WSL drives and macOS file sharing.
  for (const p of ['/mnt/c','/mnt/host','/host_mnt','/Users','/Volumes','/run/host-services','/var/run/docker.sock','/tmp/strata']) assert(!fs.existsSync(p),p)
  assert(fs.readFileSync('/TASK.md').length)
  assert.throws(() => fs.openSync('/TASK.md','a'), /EROFS|EACCES/)
  JSON.parse(fs.readFileSync('/opt/task.json','utf8'))
  assert.throws(() => fs.openSync('/opt/task.json','a'), /EROFS|EACCES/)
  assert(!fs.existsSync('/TASK_GAME.md'))
  assert.throws(() => fs.writeFileSync('/opt/test-write','x'), /EROFS|EACCES/)
  fs.writeFileSync('/tmp/sandbox-private','private')
  assert.equal(process.env.ANTHROPIC_AUTH_TOKEN,'local')
  const targets = (process.env.CHECK_BLOCKED_TARGETS || '').split(',').map(s=>s.trim()).filter(Boolean).map(entry => {
    const match = /^(.+):([0-9]{1,5})$/.exec(entry)
    assert(match, 'Bad check target: ' + entry)
    return [match[1].replace(/^\[|\]$/g,''), Number(match[2])]
  })
  assert(targets.length, 'CHECK_BLOCKED_TARGETS is empty')
  for (const [host,port] of targets) {
    await new Promise((resolve,reject) => {
      const sock = net.connect(port,host,()=>{sock.destroy(); reject(Error(host))})
      sock.setTimeout(3000,()=>sock.destroy(Error('timeout')))
      sock.on('error',e=>{console.log(host,port,e.code||e.message);resolve()})
    })
  }
  const {execFileSync} = require('node:child_process')
  execFileSync('python', ['-m','pip','check'], {stdio:'inherit'})
  // Imports only the modules the selected task installed, so check works with any task's requirements.txt.
  execFileSync('python', ['-c', `
import os, sys, importlib, importlib.util, importlib.metadata as md
assert sys.prefix == '/opt/venv'
modules = ['fastapi', 'flask', 'django', 'sqlalchemy', 'duckdb', 'numpy', 'scipy', 'pandas', 'polars', 'sklearn', 'sympy', 'networkx',
           'cv2', 'PIL', 'matplotlib', 'plotly', 'cairosvg', 'soundfile', 'openpyxl', 'docx', 'reportlab', 'pytest', 'hypothesis', 'pymorphy3',
           'prompt_toolkit', 'pexpect']
present = [m for m in modules if importlib.util.find_spec(m)]
for m in present: importlib.import_module(m)
print('Python imports OK:', ' '.join(present) or 'none of the checked modules installed')
if 'duckdb' in present:
    import duckdb
    assert duckdb.sql("SELECT 6 * 7").fetchall()[0][0] == 42
if 'pexpect' in present:
    import pexpect
    with pexpect.spawn(sys.executable, ['-c', 'import os; assert os.isatty(0); print(input().upper())'], encoding='utf-8', timeout=5, echo=False) as child:
        child.sendline('pty smoke')
        child.expect_exact('PTY SMOKE')
        child.expect(pexpect.EOF)
    assert child.exitstatus == 0
    print('Python PTY OK')
if os.environ.get('CHECK_CHROMIUM') == '1' and importlib.util.find_spec('playwright'):
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        page = browser.new_page()
        page.goto('http://127.0.0.1:3000/')
        assert page.inner_text('body') == 'SANDBOX-SMOKE'
        browser.close()
    print('Python Chromium OK')
print('Python packages:', len(list(md.distributions())))
`], {stdio:'inherit'})
  if (process.env.CHECK_CHROMIUM !== '1') {
    console.log('Chromium disabled for this task: browser and vision checks skipped')
    return
  }
  const { chromium } = require('playwright')
  const browser = await chromium.launch()
  try {
    const page = await browser.newPage()
    await page.goto('http://127.0.0.1:3000/')
    assert.equal(await page.textContent('body'),'SANDBOX-SMOKE')
    await page.screenshot({path:'/work/probe.png'})
    console.log('Chromium OK')
    await page.setContent('<div style="font:80px sans-serif">LIME</div>')
    const data = (await page.screenshot()).toString('base64')
    const r = await fetch(`http://127.0.0.1:${process.env.AGENT_API_PORT}/v1/messages`,{method:'POST',
      headers:{'content-type':'application/json'},
      body:JSON.stringify({max_tokens:1024,messages:[{role:'user',content:[
        {type:'image',source:{type:'base64',media_type:'image/png',data}},
        {type:'text',text:'Return only the word in the image.'}]}]})})
    const raw = await r.text()
    let result = {}
    try { result = JSON.parse(raw) } catch {}
    const answer = (result.content || []).filter(c => c.type === 'text').map(c => c.text).join(' ').trim()
    if (r.status===400 && /vision encoder/.test(result.error?.message)) console.warn('VISION UNAVAILABLE:',result.error.message)
    else if (r.ok && answer.replace(/[^a-z]/gi,'').toUpperCase() === 'LIME') console.log('Vision OK:', JSON.stringify(answer))
    else {
      const blocks = (result.content || []).map(c => c.type).join(',') || 'none'
      console.error('Vision response: HTTP ' + r.status + ', stop_reason=' + result.stop_reason + ', blocks=' + blocks + ', text=' + JSON.stringify(answer.slice(0, 300)))
      if (!r.ok) console.error('Body:', raw.slice(0, 600))
      assert.fail('Vision test failed')
    }
  } finally { await browser.close() }
}
check().catch(e=>{console.error(e);process.exitCode=1})
