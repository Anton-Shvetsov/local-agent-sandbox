"""Build a standalone HTML activity report from a run's saved responses."""

import argparse
from collections import Counter
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import sys


RESPONSE_NAME = re.compile(r"^(\d+)-([^-]+)-.+\.(?:sse|json|thinking\.txt)$")

# Image types the report embeds; anything else in a tool result stays as text.
IMAGE_TYPES = ("image/png", "image/jpeg", "image/gif", "image/webp")


def json_lines(path):
    with path.open(encoding="utf-8-sig", errors="replace") as stream:
        for line in stream:
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(record, dict):
                yield record


def read_sse(path):
    message = {"content": [], "usage": {}}
    blocks = {}
    arguments = {}
    errors = []
    complete = False
    with path.open(encoding="utf-8-sig", errors="replace") as stream:
        for line in stream:
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if not payload or payload == "[DONE]":
                continue
            try:
                event = json.loads(payload)
            except json.JSONDecodeError:
                errors.append("Malformed SSE data")
                continue
            kind = event.get("type")
            index = event.get("index")
            if kind == "message_start":
                message.update(event["message"])
            elif kind == "content_block_start":
                blocks[index] = dict(event["content_block"])
            elif kind == "content_block_delta":
                delta = event["delta"]
                block = blocks.setdefault(index, {})
                for field in ("thinking", "text"):
                    if field in delta:
                        block[field] = block.get(field, "") + delta[field]
                if "partial_json" in delta:
                    arguments.setdefault(index, []).append(delta["partial_json"])
            elif kind == "message_delta":
                message.update(event.get("delta", {}))
                message.setdefault("usage", {}).update(event.get("usage", {}))
            elif kind == "message_stop":
                complete = True
            elif kind == "error":
                errors.append(json.dumps(event.get("error", event), ensure_ascii=False))

    for index, parts in arguments.items():
        raw = "".join(parts)
        try:
            blocks[index]["input"] = json.loads(raw)
        except json.JSONDecodeError:
            blocks[index]["input"] = raw
            errors.append("Incomplete tool arguments")
    if blocks:
        message["content"] = [blocks[index] for index in sorted(blocks)]
    return message, complete, errors


def read_response(path):
    if path.suffix == ".sse":
        return read_sse(path)
    try:
        message = json.loads(path.read_text(encoding="utf-8-sig"))
    except json.JSONDecodeError:
        return {}, False, ["Invalid or incomplete JSON response"]
    if isinstance(message, dict) and message.get("type") == "message":
        return message, True, []
    return {}, False, [json.dumps(message, ensure_ascii=False)]


def journal_index(run, claude_dir=None):
    """Use message IDs and tool-use IDs to join optional Claude Code logs."""
    messages = {}
    results = {}
    agents = {"coordinator": "Coordinator", "unknown": "Unknown agent"}
    parents = {}
    summaries = []
    claude = (claude_dir or run / "claude") / "projects"
    for path in claude.rglob("agent-*.meta.json"):
        try:
            meta = json.loads(path.read_text(encoding="utf-8-sig"))
        except (OSError, json.JSONDecodeError):
            continue
        agent = path.name.removeprefix("agent-").removesuffix(".meta.json")
        agents[agent] = meta.get("description") or meta.get("agentType") or agent
        if meta.get("toolUseId"):
            parents[meta["toolUseId"]] = agent

    def index(path, default_agent=None):
        for event in json_lines(path):
            if event.get("type") not in ("assistant", "user"):
                continue
            parent = event.get("parent_tool_use_id")
            agent = event.get("agentId") or event.get("agent_id")
            if agent:
                agents.setdefault(agent, event.get("task_description") or agent)
                if parent:
                    parents[parent] = agent
            message = event.get("message", {})
            if event["type"] == "assistant" and message.get("id"):
                messages[message["id"]] = (
                    agent or parents.get(parent) or
                    (parent if parent else default_agent or "coordinator")
                )
            if event["type"] == "user":
                content = message.get("content", [])
                if event.get("isCompactSummary") and isinstance(content, str) and default_agent:
                    summaries.append((default_agent, content))
                if isinstance(content, list):
                    for block in content:
                        if block.get("type") == "tool_result" and block.get("tool_use_id"):
                            results[block["tool_use_id"]] = block

    events = run / "events.jsonl"
    if events.is_file():
        index(events)
    for path in sorted(claude.rglob("*.jsonl")):
        if path.name.startswith("agent-"):
            agent = path.stem.removeprefix("agent-")
            agents.setdefault(agent, agent)
            index(path, agent)
        elif path.parent.parent == claude:
            index(path, "coordinator")
    owners = {msg: parents.get(agent, agent) for msg, agent in messages.items()}
    return owners, results, agents, parents, summaries


def extract_images(result, images):
    """Move base64 images out of a tool result, so each is stored once and stays out of the text search."""
    content = result.get("content")
    if not isinstance(content, list):
        return result
    parts = []
    for part in content:
        source = part.get("source") if isinstance(part, dict) and part.get("type") == "image" else None
        if (isinstance(source, dict) and source.get("type") == "base64"
                and source.get("media_type") in IMAGE_TYPES and isinstance(source.get("data"), str)):
            key = hashlib.sha256(source["data"].encode()).hexdigest()[:16]
            images[key] = {"type": source["media_type"], "data": source["data"]}
            part = {"type": "image", "image": key}
        parts.append(part)
    return {**result, "content": parts}


def collect(run, response_dir, claude_dir=None):
    messages, results, agents, parents, summaries = journal_index(run, claude_dir)
    files = sorted(
        (path for path in response_dir.iterdir()
         if path.is_file() and RESPONSE_NAME.match(path.name)),
        key=lambda path: (int(RESPONSE_NAME.match(path.name)[1]), path.name),
    )
    raw_files = {path.stem for path in files if path.suffix in (".sse", ".json")}
    rows = []
    images = {}
    for path in files:
        match = RESPONSE_NAME.match(path.name)
        if path.name.endswith(".thinking.txt"):
            if path.name.removesuffix(".thinking.txt") in raw_files:
                continue
            message = {"content": [{"type": "thinking", "thinking": path.read_text(
                encoding="utf-8-sig", errors="replace")}]}
            complete, errors = False, ["Only the thinking log is available"]
        else:
            message, complete, errors = read_response(path)
            sidecar = path.with_suffix(".thinking.txt")
            if sidecar.is_file() and not any(
                block.get("thinking") for block in message.get("content", [])
            ):
                message.setdefault("content", []).insert(0, {
                    "type": "thinking",
                    "thinking": sidecar.read_text(encoding="utf-8-sig", errors="replace"),
                })
        agent = messages.get(message.get("id"), "unknown")
        blocks = message.get("content", [])
        compact = False
        if agent == "unknown":
            # Context compaction responses are saved by the relay. Their exact
            # summary text is saved as a user message in the compacted session.
            for block in blocks:
                body = block.get("text", "").strip()
                if body.startswith("<summary>") and body.endswith("</summary>"):
                    compact = True
                    body = body.removeprefix("<summary>").removesuffix("</summary>").strip()
                    matches = {owner for owner, summary in summaries if body and body in summary}
                    if len(matches) == 1:
                        agent = matches.pop()
        agents.setdefault(agent, agent)
        for block in blocks:
            if block.get("type") == "tool_use" and block.get("id") in results:
                block["result"] = extract_images(results[block["id"]], images)
        rows.append({
            "file": path.name,
            "time": int(match[1]),
            "effort": match[2],
            "agent": agent,
            "message": message.get("id", ""),
            "model": message.get("model", ""),
            "stop": message.get("stop_reason", ""),
            "usage": message.get("usage", {}),
            "complete": complete,
            "compact": compact,
            "errors": list(dict.fromkeys(errors)),
            "blocks": blocks,
        })
    counts = Counter(row["agent"] for row in rows)
    return {
        "run": run.name,
        "generated": datetime.now(timezone.utc).isoformat(),
        "agents": {agent: agents[agent] for agent in counts},
        "delegations": parents,
        "images": images,
        "rows": rows,
    }


PAGE = """<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Agent activity</title>
<style>
:root{color-scheme:dark;--bg:#16181c;--paper:#1d2126;--line:#343941;--muted:#a2abb7;--ink:#e7e9ed;--blue:#92bafd;--soft:#283548;--green:#73ce9d;--red:#f29ca1}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.6 system-ui,sans-serif}
header{background:var(--paper);padding:16px 24px;border-bottom:1px solid var(--line)}
header h1{font-size:20px;margin:0 0 4px;letter-spacing:-.3px}
header p{margin:0;color:var(--muted);font:12px/1.6 ui-monospace,Consolas,monospace}
.stats{display:flex;gap:16px;flex-wrap:wrap;margin-top:8px}
.stat{display:flex;align-items:baseline;gap:6px;color:var(--muted);font-size:12px}
.stat strong{color:var(--ink);font-size:14px}
.tests{margin-top:6px;font-size:12px;color:var(--muted)}
.tests summary{color:var(--ink)}
.tests .passed{color:var(--green)}
.tests .failed,.tests .error,.tests .timeout{color:var(--red)}
.tests table{border-collapse:collapse;margin:6px 0;width:100%}
.tests td,.tests th{border-top:1px solid var(--line);padding:3px 8px;text-align:left;vertical-align:top}
.tests .test-list{max-height:40vh;overflow:auto}
.tests pre{padding:2px 0;max-height:12em;overflow:auto;color:#c4cbd5}
.workspace{display:grid;grid-template-columns:255px minmax(0,1fr);height:calc(100vh - 112px);min-height:360px}
aside{background:var(--paper);border-right:1px solid var(--line);overflow:auto;padding:16px 10px}
h2{font-size:15px;margin:0 0 12px}
button,input,select{font:inherit;color:inherit}
button{cursor:pointer}
.agents button{display:flex;align-items:center;text-align:left;gap:8px;border:0;background:transparent;padding:9px 10px;border-radius:6px;width:100%;margin-bottom:2px;line-height:1.4}
.agents button:hover,.agents button.active{background:var(--soft);color:var(--blue)}
.agents .count{margin-left:auto;color:var(--muted);font-size:12px}
.main{min-width:0;display:grid;grid-template-rows:auto minmax(0,1fr)}
.toolbar{display:flex;flex-wrap:wrap;gap:10px;align-items:center;padding:10px 18px;background:var(--paper);border-bottom:1px solid var(--line)}
input,select{background:var(--bg);border:1px solid var(--line);border-radius:6px;padding:7px 10px}
input{flex:1;min-width:160px}
.hint{font-size:12px;color:var(--muted)}
.timeline{overflow:auto;padding:16px 30px 60px;scrollbar-gutter:stable}
.turn{max-width:1080px;margin:0 auto;padding:10px 0 16px;border-bottom:1px solid var(--line);content-visibility:auto;contain-intrinsic-size:auto 140px}
.turn-head{display:flex;align-items:baseline;gap:10px;color:var(--muted);font:12px/1.6 ui-monospace,Consolas,monospace;margin-bottom:10px}
.turn-head time{font-variant-numeric:tabular-nums;white-space:nowrap}
.turn-agent{color:var(--blue);font-weight:600}
.turn-head .source{margin-left:auto}
.source{border:0;background:none;color:var(--muted);font-size:12px;padding:0}
.source:hover{color:var(--blue)}
.block{margin:9px 0;min-width:0}
.message{display:grid;grid-template-columns:18px minmax(0,1fr);gap:8px}
.marker{font-size:15px;line-height:1.7;color:var(--ink)}
.message-body{min-width:0;white-space:pre-wrap;overflow-wrap:anywhere}
.message-body p{margin:0 0 8px}
.message-body h3{margin:12px 0 4px;font-size:15px}
.message-body pre{white-space:pre-wrap;background:var(--paper);border:1px solid var(--line);border-radius:5px;padding:12px;margin:8px 0}
summary{cursor:pointer;overflow-wrap:anywhere}
pre{white-space:pre-wrap;overflow-wrap:anywhere;word-break:break-word;margin:0;padding:10px 13px;font:13px/1.65 ui-monospace,Consolas,monospace}
.thinking{margin-left:26px;color:var(--muted)}
.thinking summary{font-style:italic;list-style-position:inside}
.thinking pre{border-left:2px solid var(--line);margin:6px 0 0 6px;color:#b1bac8}
.tool{margin-left:0;display:grid;grid-template-columns:18px minmax(0,1fr);gap:8px}
.tool>.marker{color:var(--green)}
.tool.error>.marker{color:var(--red)}
.tool-body{min-width:0;font:13px/1.65 ui-monospace,Consolas,monospace}
.tool-name{font-weight:700;color:var(--ink)}
.tool-target{color:#c4cbd5;overflow-wrap:anywhere}
.tool-details{margin:5px 0 3px 2px;color:var(--muted)}
.tool-details[open]>summary{color:var(--blue)}
.tool-details pre{margin:5px 0;background:var(--paper);border-left:2px solid var(--line)}
.result{margin:3px 0 7px 2px;color:var(--muted)}
.result pre{background:var(--paper);margin:4px 0;border-left:2px solid var(--line)}
.result-preview{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;display:block}
.shot{display:block;margin:6px 0;padding:0;border:1px solid var(--line);border-radius:5px;background:var(--paper);max-width:100%;overflow:auto;cursor:zoom-in}
.shot img{display:block;max-width:100%;max-height:420px}
.shot.full{cursor:zoom-out}
.shot.full img{max-width:none;max-height:none}
.field{padding:8px 0 0;color:var(--muted);font-size:12px}
.error{color:var(--red)}
.badge{font-size:11px;background:var(--soft);border-radius:4px;padding:2px 6px;color:var(--muted)}
.badge.error{color:var(--red)}
.delegate{display:inline-block;margin:4px 0 6px;padding:4px 10px;background:var(--soft);color:var(--blue);border:1px solid #41516a;border-radius:5px}
.empty{padding:24px;color:var(--muted);text-align:center}
@media(max-width:850px){.workspace{height:auto;grid-template-columns:1fr}.agents{display:flex;overflow:auto;gap:5px}.agents button{width:auto;min-width:150px}aside{border-right:0;border-bottom:1px solid var(--line);padding:9px}.timeline{overflow:visible;padding:12px 16px 35px}.toolbar{position:sticky;top:0;z-index:1}header{padding:14px 16px}}
</style>
</head>
<body>
<header><h1 id="title">Agent activity</h1><p id="subtitle"></p><div class="stats" id="stats"></div><details class="tests" id="tests" hidden></details></header>
<div class="workspace">
  <aside><h2>Агенты</h2><nav class="agents" id="agents"></nav></aside>
  <main class="main">
    <div class="toolbar">
      <input id="search" type="search" placeholder="Поиск по тексту, командам, thinking…" aria-label="Поиск">
      <select id="tool" aria-label="Тип действия"><option value="">Все действия</option></select>
      <span class="hint" id="shown"></span>
    </div>
    <div class="timeline" id="timeline"></div>
  </main>
</div>
<script id="report-data" type="application/json">__REPORT_DATA__</script>
<script>
const data = JSON.parse(document.getElementById('report-data').textContent);
const $ = id => document.getElementById(id);
function node(tag, cls, text) {
  const el = document.createElement(tag);
  if (cls) el.className = cls;
  if (text !== undefined) el.textContent = text;
  return el;
}
const stringify = value => typeof value === 'string' ? value : JSON.stringify(value, null, 2);
const agentName = id => data.agents[id] || id;
const date = ms => new Date(ms).toISOString().replace('T',' ').slice(0,19);
const shortTime = ms => date(ms).slice(11);
const tools = row => row.blocks.filter(b => b.type === 'tool_use' || b.type === 'server_tool_use');
const hasError = row => !row.complete || row.errors.length || tools(row).some(b => b.result?.is_error);
data.rows.forEach((row, i) => {
  row.index = i;
  row.search = [agentName(row.agent),row.file,row.message,JSON.stringify(row.blocks),row.errors.join(' ')].join(' ').toLowerCase();
});
const counts = Object.fromEntries(Object.keys(data.agents).map(id => [id, 0]));
const toolNames = new Set();
let errors = 0, calls = 0;
for (const row of data.rows) {
  counts[row.agent]++;
  if (hasError(row)) errors++;
  for (const b of tools(row)) { toolNames.add(b.name); calls++; }
}
$('title').textContent = data.run + ' / Действия агентов';
$('subtitle').textContent = data.rows.length ? date(data.rows[0].time) + ' — ' + date(data.rows.at(-1).time) + ' UTC' : 'Сохранённые ответы модели';
for (const [value, label] of [[data.rows.length,'Ответов модели'],[Object.keys(counts).filter(id=>id!=='unknown').length,'Агентов'],[calls,'Вызовов инструментов'],[errors,'Ошибок / неполных ответов']]) {
  const stat = node('div','stat'); stat.append(node('strong','',value),node('span','',label)); $('stats').append(stat);
}
if (data.tests) renderTests(data.tests);
function renderTests(t) {
  const s = t.summary || {};
  const box = $('tests');
  box.hidden = false;
  const head = node('summary');
  head.append(node('strong','','Тесты: '), node('span', t.status, t.status),
    ` — пройдено ${s.passed ?? 0} из ${s.total ?? 0}, баллы ${s.score ?? 0}/${s.maxScore ?? 0}` +
    (s.failed ? `, провалено ${s.failed}` : '') + (s.errors ? `, ошибок ${s.errors}` : '') + (s.skipped ? `, пропущено ${s.skipped}` : ''));
  box.append(head);
  const suites = node('table');
  suites.append(Object.assign(node('tr'), {innerHTML: '<th>Набор</th><th>Статус</th><th>Пройдено</th><th>Провалено</th><th>Ошибок</th><th>Баллы</th><th>Время, с</th>'}));
  for (const [name, x] of Object.entries(t.suites || {})) {
    const tr = node('tr');
    for (const v of [name, x.status, x.passed, x.failed, x.errors, `${x.score}/${x.maxScore}`, x.duration]) tr.append(node('td','',String(v ?? '')));
    suites.append(tr);
  }
  box.append(suites);
  const bad = (t.tests || []).filter(x => x.outcome === 'failed' || x.outcome === 'error');
  if (bad.length) {
    const list = node('div','test-list'), table = node('table');
    for (const x of bad) {
      const tr = node('tr'), td = node('td');
      td.append(node('span', x.outcome, x.outcome + ' '), node('span','',x.id));
      if (x.message) td.append(node('pre','',x.message));
      tr.append(td); table.append(tr);
    }
    list.append(table); box.append(list);
  }
}
for (const [value,label] of [['@error','Ошибки / неполные'],['@text','Сообщения'],['@thinking','Thinking'],...[...toolNames].sort().map(t=>[t,t])]) {
  const option = node('option','',label); option.value = value; $('tool').append(option);
}
let selectedAgent = '';
function chooseAgent(id) {
  selectedAgent = id;
  renderAgents(); renderTimeline();
}
function agentButton(id, label, count) {
  const button = node('button');
  button.append(node('span','',label),node('span','count',count));
  button.title = id || label;
  button.addEventListener('click', () => chooseAgent(id));
  if (id === selectedAgent) button.classList.add('active');
  $('agents').append(button);
}
function renderAgents() {
  $('agents').replaceChildren();
  agentButton('', 'Все агенты', data.rows.length);
  const ids = Object.keys(data.agents).sort((a,b) => (a==='coordinator'?-1:b==='coordinator'?1:a==='unknown'?1:b==='unknown'?-1:0));
  for (const id of ids) agentButton(id, agentName(id), counts[id]);
}
function matches(row) {
  const query = $('search').value.trim().toLowerCase(), tool = $('tool').value;
  if (selectedAgent && row.agent !== selectedAgent) return false;
  if (query && !row.search.includes(query)) return false;
  if (tool === '@error') return hasError(row);
  if (tool === '@text') return row.blocks.some(b => b.type === 'text');
  if (tool === '@thinking') return row.blocks.some(b => b.type === 'thinking');
  return !tool || tools(row).some(b => b.name === tool);
}
function renderTimeline() {
  const rows = data.rows.filter(matches);
  const timeline = $('timeline');
  timeline.replaceChildren();
  $('shown').textContent = rows.length + ' / ' + data.rows.length;
  const fragment = document.createDocumentFragment();
  for (const row of rows) fragment.append(renderTurn(row));
  timeline.append(fragment);
  if (!rows.length) timeline.append(node('p','empty',data.rows.length ? 'Нет совпадений' : 'В responses пока нет файлов ответов'));
  timeline.scrollTop = 0;
}
function collapsible(parent, title, value, open=false, cls='') {
  const details = node('details',cls); details.open = open;
  details.append(node('summary','',title));
  // Populate large outputs only when opened.
  const fill = () => {
    if (details.open && details.children.length === 1) details.append(node('pre','',stringify(value)));
  };
  details.addEventListener('toggle',fill); fill();
  parent.append(details);
  return details;
}
function firstLine(value) {
  const text = stringify(value) || '';
  return text.trim().split(/\\r?\\n/,1)[0].slice(0,200);
}
function renderText(parent, text) {
  // Keep the original text and display fenced code blocks as code.
  const sections = text.split(/(^```[^\\n]*\\n[\\s\\S]*?^```[ \\t]*$)/m);
  for (const section of sections) {
    if (!section) continue;
    if (section.startsWith('```')) {
      parent.append(node('pre','',section.slice(section.indexOf('\\n')+1,section.lastIndexOf('```')).trimEnd()));
    } else {
      parent.append(node('div','',section));
    }
  }
}
const imageUrls = {};
function imageUrl(id) {
  // One blob per image: the timeline is rebuilt on every search keystroke.
  if (!imageUrls[id]) {
    const image = data.images[id];
    const bytes = Uint8Array.from(atob(image.data), c => c.charCodeAt(0));
    imageUrls[id] = URL.createObjectURL(new Blob([bytes], {type:image.type}));
  }
  return imageUrls[id];
}
function renderImage(id, name) {
  const button = node('button','shot');
  button.title = 'Показать в полном размере / уменьшить';
  const img = node('img');
  img.alt = name || 'Изображение';
  img.addEventListener('error',()=>button.replaceWith(node('div','result error','Не удалось показать изображение')));
  try { img.src = imageUrl(id); } catch { return node('div','result error','Не удалось показать изображение'); }
  button.append(img);
  button.addEventListener('click',()=>button.classList.toggle('full'));
  return button;
}
function renderTool(block) {
  const error = block.result?.is_error;
  const card = node('section','block tool'+(error?' error':''));
  const body = node('div','tool-body');
  card.append(node('span','marker','●'),body);
  const input = block.input || {};
  const target = input.command || input.file_path || input.pattern || input.description ||
    input.path || input.query || input.url || '';
  const title = node('div');
  title.append(node('span','tool-name',block.name),node('span','tool-target','('+firstLine(target)+')'));
  body.append(title);
  const details = node('details','tool-details');
  details.append(node('summary','','Аргументы'));
  details.addEventListener('toggle', () => {
    if (!details.open || details.children.length > 1) return;
    if (input && typeof input === 'object' && !Array.isArray(input)) {
      for (const [key,value] of Object.entries(input)) {
        details.append(node('div','field',key),node('pre','',stringify(value)));
      }
    } else details.append(node('pre','',stringify(input)));
  });
  body.append(details);
  if (block.result) {
    const content = block.result.content;
    const images = Array.isArray(content) ? content.filter(p => p.type === 'image' && p.image) : [];
    const result = images.length ? content.filter(p => !images.includes(p)) : content;
    if (!images.length || result.length) {
      const label = (error ? 'Ошибка: ' : 'Результат: ') + (firstLine(result)||'пусто');
      collapsible(body,label,result,false,'result'+(error?' error':''));
    }
    for (const part of images) body.append(renderImage(part.image,input.file_path));
  } else {
    body.append(node('div','result','└ Результат отсутствует в журнале'));
  }
  const delegate = data.delegations[block.id];
  if (delegate && counts[delegate]) {
    const button = node('button','delegate','↳ Открыть агента: '+agentName(delegate)+' ('+counts[delegate]+')');
    button.addEventListener('click',()=>chooseAgent(delegate));
    body.append(button);
  }
  return card;
}
function renderTurn(row) {
  const box = node('article','turn');
  const head = node('div','turn-head');
  const time = node('time','',shortTime(row.time));
  time.title = date(row.time)+' UTC';
  head.append(time,node('span','turn-agent',agentName(row.agent)));
  if (row.compact) head.append(node('span','badge','Сжатие контекста'));
  if (hasError(row)) head.append(node('span','badge error',row.complete?'Ошибка':'Неполный ответ'));
  const source = node('button','source','№'+(row.index+1)+' · '+row.effort);
  source.title = 'Метаданные ответа';
  const metadata = node('div');
  source.addEventListener('click',()=>{
    if (metadata.children.length) metadata.replaceChildren();
    else metadata.append(node('pre','hint',stringify({file:row.file,message:row.message,agent:row.agent,model:row.model,usage:row.usage,stop:row.stop})));
  });
  head.append(source);
  box.append(head,metadata);
  for (const err of row.errors) box.append(node('p','error',err));
  for (const block of row.blocks) {
    if (block.type === 'thinking') {
      const thinking = block.thinking || '';
      if (thinking) collapsible(box,'Thinking · '+thinking.length.toLocaleString()+' симв.',thinking,false,'block thinking');
    } else if (block.type === 'text') {
      if (row.compact) {
        collapsible(box,'Сводка контекста',block.text,false,'block thinking');
      } else {
        const card = node('section','block message');
        const body = node('div','message-body');
        renderText(body,block.text || '');
        card.append(node('span','marker','●'),body);
        box.append(card);
      }
    } else if (block.type === 'tool_use' || block.type === 'server_tool_use') {
      box.append(renderTool(block));
    } else {
      collapsible(box,block.type || 'Block',block,false,'block thinking');
    }
  }
  return box;
}
$('search').addEventListener('input',renderTimeline);
$('tool').addEventListener('change',renderTimeline);
renderAgents(); renderTimeline();
</script>
</body>
</html>
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path, help="Run directory or its responses directory")
    parser.add_argument("--claude-dir", type=Path, help="Claude Code log directory (default: RUN/claude)")
    parser.add_argument("-o", "--output", type=Path, help="Output HTML (default: RUN/responses.html; - for stdout)")
    parser.add_argument("--tests", type=Path, help="Tester results.json to show in the header (default: RUN/test-results/results.json)")
    args = parser.parse_args()
    directory = args.run.resolve()
    if directory.name == "responses":
        run, response_dir = directory.parent, directory
    else:
        run, response_dir = directory, directory / "responses"
    if not response_dir.is_dir():
        parser.error(f"Responses directory not found: {response_dir}")
    output = args.output or run / "responses.html"
    data = collect(run, response_dir, args.claude_dir)
    tests_path = args.tests or run / "test-results" / "results.json"
    if tests_path.is_file():
        try:
            data["tests"] = json.loads(tests_path.read_text(encoding="utf-8"))
        except ValueError as error:
            print(f"Ignoring unreadable {tests_path}: {error}", file=sys.stderr)
    payload = json.dumps(data, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c")
    html = PAGE.replace("__REPORT_DATA__", payload)
    if output == Path("-"):
        sys.stdout.buffer.write(html.encode("utf-8"))
    else:
        output.write_text(html, encoding="utf-8")
        print(f"{output.resolve()} ({len(data['rows'])} responses)")


if __name__ == "__main__":
    main()
