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
//   node verify/agent-tape.mjs <profile> <session-id> [--follow] [--label NAME] [--tz-offset-min N]
//   node verify/agent-tape.mjs <profile> --list            sessions in that profile
// <profile> is the OpenClaw profile (builder, reviewer); the agent id is the same name.
// --follow keeps printing new events as the agent works (for recording a take live).
import { DatabaseSync } from 'node:sqlite';
import os from 'node:os';
import path from 'node:path';

const args = process.argv.slice(2);
const flag = (n) => { const i = args.indexOf(n); return i >= 0 ? args.splice(i, 2)[1] : undefined; };
const follow = args.includes('--follow') && args.splice(args.indexOf('--follow'), 1);
const list = args.includes('--list') && args.splice(args.indexOf('--list'), 1);
const label = flag('--label');
const tzOffsetMin = Number(flag('--tz-offset-min') ?? 0);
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

function show(ev) {
  const m = ev.message;
  if (!m) return;
  const at = clock(ev.timestamp || new Date().toISOString());
  if (m.role === 'user') {
    const t = (m.content || []).filter((c) => c.type === 'text').map((c) => c.text).join(' ');
    if (t) console.log(`${color(DIM, at)} ${who} ${color(DIM, '<= ' + cut(t.replace(/\s+/g, ' '), 200))}`);
  } else if (m.role === 'assistant') {
    for (const c of m.content || []) {
      if (c.type === 'toolCall') console.log(`${color(DIM, at)} ${who} ${describeCall(c)}`);
      else if (c.type === 'text' && c.text.trim()) console.log(`${color(DIM, at)} ${who} ${color(DIM, '# ' + cut(c.text.trim().replace(/\s+/g, ' '), 240))}`);
    }
  } else if (m.role === 'toolResult') {
    const text = (m.content || []).filter((c) => c.type === 'text').map((c) => c.text).join('\n')
      .replace(/\n*\(Command exited with code \d+\)\s*$/, '');
    const code = m.details?.exitCode;
    const body = indent(text);
    if (text.trim()) console.log(/denied|refused|forbidden|E403|403/i.test(text) ? color(RED, body) : body);
    if (typeof code === 'number' && code !== 0) console.log(pad + color(RED, `(exit ${code})`));
    else if (typeof code === 'number') console.log(pad + color(GREEN, '(exit 0)'));
  }
}

let last = -1;
const q = db.prepare('select seq, event_json from transcript_events where session_id = ? and seq > ? order by seq');
function drain() {
  for (const r of q.all(sessionId, last)) {
    last = r.seq;
    try { show(JSON.parse(r.event_json)); } catch { /* not a message event */ }
  }
}
drain();
if (follow) setInterval(drain, 500);
