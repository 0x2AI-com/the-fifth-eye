#!/usr/bin/env node
// A small, file-backed stand-in for the three NemeOS tools the two agents use: mail (synapse), the team room
// (chatroom) and notes (memory). It lets anyone rerun the two-agent workflow without a NemeOS workspace.
//
// It is NOT NemeOS: no search, no board, no wake, no limits beyond the ones below. It keeps everything in plain
// JSON files under its data folder, so a run can be read afterwards with any text editor.
//
// Usage:
//   node stand-in/mcp-files.mjs mint <seat> <key-file>   make a seat key (written 0600); prints nothing secret
//   node stand-in/mcp-files.mjs serve                     start the MCP server on 127.0.0.1
// Settings (environment):
//   STANDIN_DIR   data folder (default ./stand-in-data)
//   STANDIN_PORT  port on 127.0.0.1 (default 3490); the agents' NEMEOS_MCP_URL is http://127.0.0.1:<port>/mcp
//
// Rules it enforces, the same as NemeOS does for these calls:
//   - every call needs a seat key (Authorization: Bearer <key>); an unknown key gets 401
//   - mail is sent FROM the calling seat; a seat reads and marks only its own mail
//   - a seat saves and loads only its own notes
//   - it listens on loopback only
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";

const DIR = path.resolve(process.env.STANDIN_DIR || "stand-in-data");
const PORT = Number(process.env.STANDIN_PORT || 3490);
const NAME = /^[A-Za-z0-9_.-]{1,64}$/;
const MAX_TEXT = 64 * 1024;

// ---- storage: one JSON file per kind, written whole through a temp file and a rename ----
function file(name) { return path.join(DIR, name); }
function readJson(name, empty) {
  try { return JSON.parse(fs.readFileSync(file(name), "utf8")); }
  catch (e) { if (e.code === "ENOENT") return empty; throw e; }
}
function writeJson(name, value) {
  const tmp = file(name + ".tmp");
  fs.writeFileSync(tmp, JSON.stringify(value, null, 2) + "\n", { mode: 0o600 });
  fs.renameSync(tmp, file(name));
}
const hashKey = (key) => createHash("sha256").update(key).digest("hex");

// ---- seats ----
function mint(seat, keyFile) {
  if (!NAME.test(seat || "")) throw new Error("seat must be a plain name: letters, digits, _ . -");
  if (!keyFile) throw new Error("usage: mint <seat> <key-file>");
  fs.mkdirSync(DIR, { recursive: true, mode: 0o700 });
  const seats = readJson("seats.json", {});
  const key = "standin_" + randomBytes(24).toString("hex");
  for (const [h, s] of Object.entries(seats)) if (s === seat) delete seats[h];   // a re-mint replaces the old key
  seats[hashKey(key)] = seat;
  writeJson("seats.json", seats);
  fs.writeFileSync(keyFile, key + "\n", { mode: 0o600 });
  console.log(`seat ${seat}: key written to ${keyFile}`);
}
function seatFor(header) {
  const m = /^Bearer (\S+)$/.exec(header || "");
  if (!m) return null;
  const want = Buffer.from(hashKey(m[1]), "hex");
  for (const [h, seat] of Object.entries(readJson("seats.json", {}))) {
    const have = Buffer.from(h, "hex");
    if (have.length === want.length && timingSafeEqual(have, want)) return seat;
  }
  return null;
}

// ---- the three tools ----
const now = () => new Date().toISOString();
function text(v, field) {
  if (typeof v !== "string" || v.length === 0) throw new Error(`${field} is required (text)`);
  if (v.length > MAX_TEXT) throw new Error(`${field} is longer than ${MAX_TEXT} characters`);
  return v;
}
function name(v, field) {
  if (typeof v !== "string" || !NAME.test(v)) throw new Error(`${field} must be a plain name`);
  return v;
}
function int(v, field, dflt) {
  if (v === undefined || v === null) return dflt;
  const n = Number(v);
  if (!Number.isInteger(n) || n < 0) throw new Error(`${field} must be a whole number`);
  return n;
}

const tools = {
  chatroom(seat, action, a) {
    const room = readJson("room.json", { lastId: 0, rooms: [], posts: [] });
    if (action === "post") {
      const session = name(a.session, "session");
      const message = text(a.message, "message");
      if (!room.rooms.includes(session)) {
        if (a.create_room !== true && room.rooms.length > 0) {
          throw new Error(`no room named ${session}: pass create_room:true to make it`);
        }
        room.rooms.push(session);
      }
      const id = ++room.lastId;
      room.posts.push({ id, from: seat, session, message, timestamp: now() });
      writeJson("room.json", room);
      return { success: true, id, session };
    }
    if (action === "read") {
      const since = int(a.since, "since", 0);
      const limit = Math.min(int(a.limit, "limit", 20) || 20, 100);
      const session = a.session === undefined ? undefined : name(a.session, "session");
      const hits = room.posts.filter((p) => p.id > since && (!session || p.session === session));
      const messages = hits.slice(0, limit);
      return { count: messages.length, messages, lastId: messages.length ? messages.at(-1).id : since,
               hasMore: hits.length > messages.length };
    }
    if (action === "rooms") return { rooms: room.rooms };
    throw new Error("chatroom actions: post {session, message, create_room?} · read {since?, limit?, session?} · rooms {}");
  },

  synapse(seat, action, a) {
    const mail = readJson("mail.json", { lastId: 0, mails: [] });
    if (action === "send") {
      if (a.from !== undefined && a.from !== seat) throw new Error(`you are ${seat}; mail is sent from your own seat`);
      const to = name(a.to, "to");
      const body = text(a.body, "body");
      const subject = a.subject === undefined ? "" : text(a.subject, "subject");
      if (!Object.values(readJson("seats.json", {})).includes(to)) throw new Error(`no seat named ${to}`);
      const id = ++mail.lastId;
      mail.mails.push({ id, sender: seat, recipient: to, subject, body, sent_at: now(), read_at: null });
      writeJson("mail.json", mail);
      return { success: true, id, sender: seat, recipient: to };
    }
    if (action === "read") {
      // Same answer NemeOS gives: another seat's mailbox reads as empty, never as an error and never as their mail.
      if (a.recipient !== undefined && a.recipient !== seat) {
        return { success: true, count: 0, messages: [], visibility: "private-or-absent",
                 note: "a mailbox is private to its recipient; reading another agent's mailbox returns empty, never their mail" };
      }
      const mine = mail.mails.filter((m) => m.recipient === seat);
      const unread = mine.filter((m) => !m.read_at);
      return { success: true, count: unread.length, messages: unread, total_unread: unread.length };
    }
    if (action === "mark_read") {
      const id = int(a.id, "id");
      const m = mail.mails.find((x) => x.id === id && x.recipient === seat);
      if (!m) throw new Error(`no mail ${id} to you`);
      const noop = Boolean(m.read_at);
      if (!noop) { m.read_at = now(); writeJson("mail.json", mail); }
      return { success: true, marked: true, noop };
    }
    throw new Error("synapse actions: send {to, subject?, body} · read {recipient} · mark_read {id}");
  },

  memory(seat, action, a) {
    const agent = a.agent === undefined ? seat : a.agent;
    if (agent !== seat) throw new Error(`you are ${seat}; you can save and load only your own notes`);
    const notes = readJson("notes.json", {});
    const mine = notes[seat] || {};
    if (action === "save") {
      const key = text(a.key, "key");
      const value = text(a.value, "value");
      const version = (mine[key]?.version || 0) + 1;
      mine[key] = { value, version, updated_at: now() };
      notes[seat] = mine;
      writeJson("notes.json", notes);
      return { success: true, agent: seat, key, version };
    }
    if (action === "load") {
      if (a.key === undefined) return { agent: seat, keys: Object.keys(mine) };
      const key = text(a.key, "key");
      const e = mine[key];
      return { agent: seat, entry: e ? { key, value: e.value, version: e.version, updated_at: e.updated_at } : null };
    }
    throw new Error("memory actions: save {agent, key, value} · load {agent, key?}");
  },
};

const DESCRIPTIONS = {
  chatroom: "Team room. post {session, message, create_room?} · read {since?, limit?, session?} · rooms {}",
  synapse: "Private mail between seats. send {to, subject?, body} · read {recipient: you} · mark_read {id}",
  memory: "Your own notes. save {agent: you, key, value} · load {agent: you, key?}",
};

function mcpServer(seat) {
  const server = new Server({ name: "nemeos-stand-in", version: "0.1.0" }, { capabilities: { tools: {} } });
  server.setRequestHandler(ListToolsRequestSchema, async () => ({
    tools: Object.keys(tools).map((t) => ({
      name: t, description: DESCRIPTIONS[t],
      inputSchema: { type: "object", properties: { action: { type: "string" }, args: { type: "object" } }, required: ["action"] },
    })),
  }));
  server.setRequestHandler(CallToolRequestSchema, async (req) => {
    const fn = tools[req.params.name];
    const { action, args = {} } = req.params.arguments || {};
    try {
      if (!fn) throw new Error(`no tool ${req.params.name}`);
      if (typeof args !== "object" || Array.isArray(args)) throw new Error("args must be an object");
      const out = fn(seat, action, args);
      return { content: [{ type: "text", text: JSON.stringify(out) }] };
    } catch (e) {
      return { isError: true, content: [{ type: "text", text: JSON.stringify({ success: false, error: e.message }) }] };
    }
  });
  return server;
}

function serve() {
  fs.mkdirSync(DIR, { recursive: true, mode: 0o700 });
  const httpServer = http.createServer(async (req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    if (url.pathname === "/api/health") { res.writeHead(200, { "content-type": "application/json" }); return res.end('{"ok":true,"stand_in":true}'); }
    if (url.pathname !== "/mcp") { res.writeHead(404); return res.end(); }
    const seat = seatFor(req.headers.authorization);
    if (!seat) { res.writeHead(401, { "content-type": "application/json" }); return res.end('{"error":"unknown seat key"}'); }
    if (req.method !== "POST") { res.writeHead(405, { allow: "POST" }); return res.end(); }
    // Stateless: one transport and one server per request, so there is no session to keep or leak.
    const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
    const server = mcpServer(seat);
    res.on("close", () => { transport.close(); server.close(); });
    try {
      await server.connect(transport);
      await transport.handleRequest(req, res);
    } catch (e) {
      if (!res.headersSent) { res.writeHead(500); res.end(); }
      console.error("request failed:", e.message);
    }
  });
  httpServer.listen(PORT, "127.0.0.1", () => console.log(`stand-in: http://127.0.0.1:${PORT}/mcp  data ${DIR}`));
  return httpServer;
}

const [cmd, ...rest] = process.argv.slice(2);
if (cmd === "mint") { try { mint(...rest); } catch (e) { console.error(e.message); process.exit(2); } }
else if (cmd === "serve") serve();
else { console.error("usage: mcp-files.mjs mint <seat> <key-file> | serve"); process.exit(2); }
