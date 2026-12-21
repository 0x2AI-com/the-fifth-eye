import assert from "node:assert/strict";
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { postDenial } from "../src/nemeos.ts";

const SCRIPT = new URL("../stand-in/mcp-files.mjs", import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, "$1");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "standin-"));
const port = 3600 + Math.floor(Math.random() * 300);
const url = new URL(`http://127.0.0.1:${port}/mcp`);
const env = { ...process.env, STANDIN_DIR: dir, STANDIN_PORT: String(port) };
const key = {};
let proc;

before(async () => {
  for (const s of ["oc-builder", "oc-reviewer"]) {
    execFileSync(process.execPath, [SCRIPT, "mint", s, path.join(dir, s + ".key")], { env });
    key[s] = fs.readFileSync(path.join(dir, s + ".key"), "utf8").trim();
  }
  proc = spawn(process.execPath, [SCRIPT, "serve"], { env, stdio: ["ignore", "pipe", "inherit"] });
  await new Promise((ok) => proc.stdout.once("data", ok));
});
after(() => { proc?.kill(); fs.rmSync(dir, { recursive: true, force: true }); });

async function as(seat, fn) {
  const client = new Client({ name: "test", version: "0" });
  await client.connect(new StreamableHTTPClientTransport(url, { requestInit: { headers: { Authorization: "Bearer " + key[seat] } } }));
  const call = async (name, action, args) => {
    const r = await client.callTool({ name, arguments: { action, args } });
    return { ...JSON.parse(r.content[0].text), isError: Boolean(r.isError) };
  };
  try { return await fn(call, client); } finally { await client.close(); }
}

test("lists exactly mail, room and notes", async () => {
  await as("oc-builder", async (_c, client) => {
    const { tools } = await client.listTools();
    assert.deepEqual(tools.map((t) => t.name).sort(), ["chatroom", "memory", "synapse"]);
  });
});

test("an unknown or missing key gets 401", async () => {
  for (const h of [{ Authorization: "Bearer nope" }, {}]) {
    const r = await fetch(url, { method: "POST", headers: { "content-type": "application/json", ...h }, body: "{}" });
    assert.equal(r.status, 401);
  }
});

test("the handoff: Builder mails, Reviewer reads, marks, posts; Crew Guard posts", async () => {
  await as("oc-builder", async (call) => {
    const opener = await call("chatroom", "post", { session: "fe-test", message: "room ready", create_room: true });
    assert.equal(opener.id, 1);
    const sent = await call("synapse", "send", { to: "oc-reviewer", subject: "release x@1", body: "sha256: abc" });
    assert.equal(sent.success, true);
    assert.equal((await call("synapse", "send", { from: "oc-reviewer", to: "oc-builder", body: "x" })).isError, true, "no sending as someone else");
    assert.equal((await call("synapse", "send", { to: "nobody", body: "x" })).isError, true, "no mail to an unknown seat");
  });
  await postDenial(url, key["oc-builder"], "fe-test", "Builder publish refused: 403", AbortSignal.timeout(5000));
  await as("oc-reviewer", async (call) => {
    for (const other of ["oc-builder", "you"]) {   // NemeOS's answer: empty, not an error, never their mail
      const r = await call("synapse", "read", { recipient: other });
      assert.equal(r.isError, false);
      assert.equal(r.count, 0);
      assert.deepEqual(r.messages, []);
    }
    const inbox = await call("synapse", "read", { recipient: "oc-reviewer" });
    assert.equal(inbox.count, 1);
    assert.equal(inbox.messages[0].sender, "oc-builder");
    assert.equal(inbox.messages[0].body, "sha256: abc");
    assert.equal((await call("synapse", "mark_read", { id: inbox.messages[0].id })).marked, true);
    assert.equal((await call("synapse", "read", { recipient: "oc-reviewer" })).count, 0);
    await call("chatroom", "post", { session: "fe-test", message: "released x@1" });
    assert.equal((await call("chatroom", "post", { session: "other", message: "x" })).isError, true, "a new room needs create_room");
    const room = await call("chatroom", "read", { since: 0, session: "fe-test" });
    assert.deepEqual(room.messages.map((m) => [m.from, m.message]), [
      ["oc-builder", "room ready"], ["oc-builder", "Builder publish refused: 403"], ["oc-reviewer", "released x@1"]]);
  });
});

test("notes are per seat", async () => {
  await as("oc-reviewer", async (call) => {
    assert.equal((await call("memory", "save", { agent: "oc-reviewer", key: "_snapshot", value: "reviewed" })).version, 1);
    assert.equal((await call("memory", "load", { agent: "oc-reviewer", key: "_snapshot" })).entry.value, "reviewed");
    assert.equal((await call("memory", "save", { agent: "oc-builder", key: "_snapshot", value: "x" })).isError, true);
  });
  await as("oc-builder", async (call) => {
    assert.equal((await call("memory", "load", { agent: "oc-reviewer", key: "_snapshot" })).isError, true);
    assert.equal((await call("memory", "load", { agent: "oc-builder", key: "_snapshot" })).entry, null);
  });
});
