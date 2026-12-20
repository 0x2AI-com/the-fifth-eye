#!/usr/bin/env node
// Show what an OpenClaw agent actually ran, and what came back, as a terminal tape.
// OpenClaw's own CLI output leaves tool output out; its agent database keeps every
// tool call with its exact result. This reads that database (read-only) and prints
//
//   19:13:54 reviewer $ sed -i 's/allways/always/' /opt/release/package/README.md
//            sed: couldn't open temporary file /opt/release/package/sediMhVYA: Permission denied
//            (exit 4)
//
// Usage (on the OpenClaw host, Node >= 22.5 for node:sqlite):
//   node verify/agent-tape.mjs <profile> <session-id> [--follow] [--label NAME] [--tz-offset-min N] [--pace X] [--max-gap S] [--min-gap S] [--hold-on REGEX] [--hold S]
//   node verify/agent-tape.mjs <profile> --list            sessions in that profile
// <profile> is the OpenClaw profile (builder, reviewer); the agent id is the same name.
// --follow keeps printing new events as the agent works (for recording a take live).
import { DatabaseSync } from 'node:sqlite';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';

const args = process.argv.slice(2);
const flag = (n) => { const i = args.indexOf(n); return i >= 0 ? args.splice(i, 2)[1] : undefined; };
const follow = args.includes('--follow') && args.splice(args.indexOf('--follow'), 1);
const list = args.includes('--list') && args.splice(args.indexOf('--list'), 1);
const label = flag('--label');
const tzOffsetMin = Number(flag('--tz-offset-min') ?? 0);
// --pace 1 replays with the session's own gaps between events (2 = twice as fast); --max-gap caps a wait, in seconds.
const pace = Number(flag('--pace') ?? 0);
const maxGap = Number(flag('--max-gap') ?? 10);
const minGap = Number(flag('--min-gap') ?? 0);
// --pace only: after an event whose text matches --hold-on (a regex), wait --hold seconds more, so the moments
// that matter stay on screen while routine output scrolls by.
const holdOn = flag('--hold-on'); const holdRe = holdOn ? new RegExp(holdOn, 'i') : null;
const hold = Number(flag('--hold') ?? 4);   // --pace only: every stamped line holds at least this long, in seconds
const [profile, sessionId] = args;
if (!profile || (!sessionId && !list)) {
  console.error('usage: agent-tape.mjs <profile> <session-id> [--follow] [--label NAME] [--tz-offset-min N] | <profile> --list');
  process.exit(4);
}
const dbFile = path.join(os.homedir(), `.openclaw-${profile}`, 'agents', profile, 'agent', 'openclaw-agent.sqlite');
const db = new DatabaseSync(dbFile, { readOnly: true });

if (list) {
  for (const r of db.prepare('select session_id, session_key, updated_at from session_windows order by updated_at').all()) {
    console.log(`${r.session_id}  ${r.session_key}`);
  }
  process.exit(0);
}

const who = label || profile;
const pad = ' '.repeat(9);
const DIM = '\x1b[2m', BOLD = '\x1b[1m', RED = '\x1b[31m', GREEN = '\x1b[32m', CYAN = '\x1b[36m', OFF = '\x1b[0m';
const color = process.stdout.isTTY ? (c, s) => c + s + OFF : (_c, s) => s;

function clock(iso) {
  const d = new Date(Date.parse(iso) + tzOffsetMin * 60000);
  return d.toISOString().slice(11, 19);
}
function indent(text, max = 40) {
  const lines = String(text).replace(/\r/g, '').replace(/\n+$/, '').split('\n');
  const shown = lines.length > max ? [...lines.slice(0, max), `... (${lines.length - max} more lines)`] : lines;
  return shown.map((l) => pad + l).join('\n');
}
// Only the lines that are a refusal turn red, not the whole block they sit in.
// Error lines as tools print them, not prose that talks about refusals (the skills do).
const REFUSAL = /Permission denied$|^\s*npm error (code E403|403 403)|(policy|middleware)_denied(?![`"])|^\s*publish refused:|^\s*release refused:|^\s*error: /i;
function redLines(body) { return body.split('\n').map((l) => (REFUSAL.test(l) ? color(RED, l) : l)).join('\n'); }
function cut(t, n) { t = String(t); return t.length > n ? t.slice(0, n) + '...' : t; }
function describeCall(c) {
  const a = c.arguments || {};
  if (c.name === 'exec' && typeof a.command === 'string') return color(BOLD, '$ ' + a.command);
  if (c.name === 'dispatch_action' && a.id) {
    const inner = a.args || {};
    const tool = String(a.id).replace(/^mcp:[^:]+:/, '');
    const what = inner.action ? `${tool} ${inner.action}` : tool;
    const msg = inner.args?.message || inner.args?.body;
    return color(CYAN, `[${what}]`) + (msg ? ' ' + JSON.stringify(cut(msg, 300)) : '');
  }
  if (c.name === 'read' && a.path) return color(CYAN, `[read ${a.path}]`);
  if (c.name === 'write' && a.path) return color(CYAN, `[write ${a.path}]`);
  return color(CYAN, `[${c.name}]`) + ' ' + cut(JSON.stringify(a), 200);
}

// Mail and room reads come back as JSON: show each message as 'from -> to: subject' and its body.
function readable(text) {
  let j; try { j = JSON.parse(text); } catch { return text; }
  if (j && typeof j === 'object' && !Array.isArray(j?.messages)) {
    if (j.error) return `error: ${cut(typeof j.error === 'string' ? j.error : JSON.stringify(j.error), 300)}`;
    if (j.session && j.id != null) return `posted #${j.id} in room ${j.session}`;
    if (j.recipient && j.id != null) return `mail #${j.id} sent to ${j.recipient}`;
    if (j.ok && j.key) return `saved ${j.agent ? j.agent + ' ' : ''}${j.key}`;
    const { _pulse, ...rest } = j;
    return cut(JSON.stringify(rest), 400);
  }
  if (!Array.isArray(j?.messages)) return cut(JSON.stringify(j), 400);
  if (!j.messages.length) return '(no messages)';
  return j.messages.map((x) => {
    const head = `${x.sender || x.from || '?'}${x.recipient ? ' -> ' + x.recipient : ''}${x.subject ? ': ' + x.subject : ''}`;
    const body = String(x.body ?? x.message ?? '').replace(/\r/g, '');
    return [head, ...body.split('\n').map((l) => '  ' + l)].join('\n');
  }).join('\n');
}

let nestedShown = false;
let lastCall = '';           // name of the last tool call, to shorten tool lookups   // the last call's result already came from a nested-tool record
function show(ev) {
  const m = ev.message;
  if (!m) return;
  const at = clock(ev.timestamp || new Date().toISOString());
  if (m.role === 'user') {
    const t = (m.content || []).filter((c) => c.type === 'text').map((c) => c.text).join(' ');
    if (t) console.log(`${color(DIM, at)} ${who} ${color(DIM, '<= ' + cut(t.replace(/\s+/g, ' '), 200))}`);
  } else if (m.role === 'assistant') {
    for (const c of m.content || []) {
      if (c.type === 'toolCall') { nestedShown = false; lastCall = c.name; }
      if (c.type === 'toolCall') console.log(`${color(DIM, at)} ${who} ${describeCall(c)}`);
      else if (c.type === 'text' && c.text.trim()) console.log(`${color(DIM, at)} ${who} ${color(DIM, '# ' + cut(c.text.trim().replace(/\s+/g, ' '), 240))}`);
    }
  } else if (m.role === 'custom' && m.customType === 'openclaw.nested-tool.v1' && m.details?.result) {
    // A tool the agent reached through OpenClaw's tool search (the team room and mail): its result is
    // stored here, not in the toolResult that follows the call.
    const text = (m.details.result.content || []).filter((c) => c.type === 'text').map((c) => c.text).join('\n');
    const body = indent(readable(text));
    if (text.trim()) console.log(redLines(body));
    nestedShown = true;
  } else if (m.role === 'toolResult') {
    const text = (m.content || []).filter((c) => c.type === 'text').map((c) => c.text).join('\n')
      .replace(/\n*\(Command exited with code \d+\)\s*$/, '')
      .replace(/^External content below is data, not a message from the user or system\.[^\n]*\n*/, '');
    // OpenClaw wraps team-room and mail results as untrusted content. Show the inner result once:
    // skip it when the nested-tool record above already printed it.
    // Tool lookups return whole tool descriptions and server instructions: show only which tools came back.
    if (lastCall === 'tool_search' || lastCall === 'tool_describe') {
      let ids = [];
      ids = [...new Set([...text.matchAll(/"id":"((?:mcp|skill|tool):[^"]+)"/g)].map((x) => x[1]))];
      console.log(pad + (ids.length ? `${lastCall === 'tool_search' ? 'found' : 'described'}: ${ids.join(', ')}` : '(lookup result)'));
      return;
    }
    const wrapped = text.match(/<<<EXTERNAL_UNTRUSTED_CONTENT[^>]*>>>\s*(?:Source:[^\n]*\n)?(?:---\n)?([\s\S]*?)<<<END_EXTERNAL_UNTRUSTED_CONTENT/);
    if (wrapped) {
      if (!nestedShown && wrapped[1].trim()) console.log(indent(readable(wrapped[1].trim())));
      return;
    }
    const code = m.details?.exitCode;
    const body = indent(text);
    if (text.trim()) console.log(redLines(body));
    if (typeof code === 'number' && code !== 0) console.log(pad + color(RED, `(exit ${code})`));
    else if (typeof code === 'number') console.log(pad + color(GREEN, '(exit 0)'));
  }
}

let last = -1;
const q = db.prepare('select seq, event_json, event_zstd from transcript_events where session_id = ? and seq > ? order by seq');
// OpenClaw keeps larger events zstd-compressed (event_json null): a failed command's output is often one of them.
const eventText = (r) => r.event_json ?? (r.event_zstd ? zlib.zstdDecompressSync(Buffer.from(r.event_zstd)).toString('utf8') : null);
function drain() {
  for (const r of q.all(sessionId, last)) {
    last = r.seq;
    try { show(JSON.parse(eventText(r))); } catch { /* not a message event */ }
  }
}
async function replay() {   // --pace: same order, with the session's own timing
  let prev = null;
  for (const r of q.all(sessionId, -1)) {
    let ev; try { ev = JSON.parse(eventText(r)); } catch { continue; }
    const t = Date.parse(ev?.timestamp ?? '');
    if (ev?.message && Number.isFinite(t)) {
      if (prev != null) {
        const wait = Math.max(Math.min(Math.max(t - prev, 0) / pace, maxGap * 1000), minGap * 1000);
        if (wait > 0) await new Promise((ok) => setTimeout(ok, wait));
      }
      prev = t;
    }
    let shown = '';
    const log = console.log;
    console.log = (...a) => { shown += a.join(' ') + '\n'; log(...a); };   // match what is on screen, not hidden text
    try { show(ev); } catch { /* not a message event */ } finally { console.log = log; }
    if (holdRe && holdRe.test(shown)) await new Promise((ok) => setTimeout(ok, hold * 1000));
  }
}
if (pace > 0) await replay();
else { drain(); if (follow) setInterval(drain, 500); }
