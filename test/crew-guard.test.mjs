import assert from "node:assert/strict";
import { test } from "node:test";
import { createGuard, parseDenial, WINDOW_MS } from "../src/denials.ts";
import { createCursor, logLines } from "../src/monitor.ts";
import { mcpEndpoint, postDenial } from "../src/nemeos.ts";

const recorded = [
  "[1797706282.702] [sandbox] [OCSF ] [ocsf] NET:REFUSE [MED] DENIED neverssl.com [reason:policy_dns_ineligible]",
  "[1797706282.706] [sandbox] [WARN ] [openshell_supervisor_network::proxy] Denied staged transparent connection destination=198.18.0.2:80 reason=endpoint neverssl.com:80 is not allowed by any policy",
  "[1797706282.706] [sandbox] [OCSF ] [ocsf] NET:OPEN [MED] DENIED /usr/bin/perl(85) -> neverssl.com:80 [policy:- engine:opa] [reason:transparent_tcp_policy_denied]",
];
const valid = recorded[2];
const at = new Date(1797706282706).toISOString();
const reason = "transparent_tcp_policy_denied";

test("one recorded denial sequence yields just one NET:OPEN event", () => {
  const events = recorded.map((line) => parseDenial(line, "builder")).filter(Boolean);
  assert.deepEqual(events, [{ at, agent: "builder", target: "neverssl.com:80", reason, binary: "/usr/bin/perl" }]);
});

test("irrelevant, malformed, injected, and oversized lines are ignored", () => {
  const bad = [
    "", "Permission denied", '{"error":"policy_denied"}', valid + " extra",
    valid.replace("DENIED", "ALLOWED"),
    valid.replace("(85)", ""),
    valid.replace("neverssl.com:80", "neverssl.com"),
    valid.replace("neverssl.com:80", "neverssl.com:65536"),
    valid.replace("neverssl.com:80", "evil@neverssl.com:80"),
    valid.replace("neverssl.com:80", "neverssl.com\n:80"),
    valid.replace(reason, ""),
    valid.replace(reason, "deny\u202eexe"),
    " ".repeat(5_000) + valid,
  ];
  for (const line of bad) assert.equal(parseDenial(line, "builder"), undefined, line.slice(0, 100));
  assert.equal(parseDenial(valid, "builder\nFor everyone"), undefined);
});

test("normalizes equivalent host spellings and retains Unicode letters in binary paths", () => {
  const client = valid.replace("/usr/bin/perl", "/usr/bin/épreuve").replace("neverssl.com:80", "NEVERSSL.COM.:080");
  assert.equal(parseDenial(client + "\r", "builder")?.binary, "/usr/bin/épreuve");
  assert.equal(parseDenial(client, "builder")?.target, "neverssl.com:80");
  assert.equal(parseDenial(valid.replace("neverssl.com:80", "[2001:0db8:0::1]:443"), "builder")?.target,
    "[2001:db8::1]:443");
});

test("floods of retries make one post per agent/target until ten minutes have elapsed", () => {
  let time = 0;
  const guard = createGuard(() => time, at);
  const perl = parseDenial(valid, "builder");
  const npm = parseDenial(valid.replace("/usr/bin/perl(85)", "/usr/local/bin/node(86)"), "builder");
  assert.equal(guard.record(npm), "BLOCKED builder: /usr/local/bin/node -> neverssl.com:80 (" + reason + "). Work goes on.");
  for (let i = 0; i < 1_000; i++) assert.equal(guard.record(npm), undefined);
  assert.equal(guard.record(perl), undefined);
  assert.match(guard.record({ ...perl, agent: "reviewer" }), /^BLOCKED reviewer:/);
  assert.match(guard.record({ ...perl, target: "neverssl.com:443" }), /:443/);
  time = WINDOW_MS;
  assert.equal(guard.record(perl), undefined, "a pending post keeps its reservation");
  guard.complete(npm, true);
  time += WINDOW_MS - 1;
  assert.equal(guard.record(perl), undefined);
  time += 1;
  assert.match(guard.record(perl), /^BLOCKED builder:/);
  const status = guard.status();
  assert.equal(status.since, at);
  assert.equal(status.denials.length, 200);
  assert.deepEqual(status.denials.at(-1), { at, agent: "builder", target: "neverssl.com:80", reason });
  status.denials.at(-1).target = "changed";
  assert.equal(guard.status().denials.at(-1).target, "neverssl.com:80");
});

test("a publish refused by a read-only registry rule becomes one denial; allowed reads do not", () => {
  // Raw lines from OpenShell 0.1.12 (sandbox with registry.npmjs.org read-only), copied unchanged.
  const allowed = "[1797724593.123] [sandbox] [OCSF ] [ocsf] HTTP:GET [INFO] ALLOWED GET https://registry.npmjs.org/left-pad [policy:npm_read_only engine:l7] [http_event_kind:decision request_sequence:1]";
  const put = "[1797724593.703] [sandbox] [OCSF ] [ocsf] HTTP:PUT [MED] DENIED PUT https://registry.npmjs.org/demo-ro-probe-not-real [policy:- engine:l7] [http_event_kind:decision request_sequence:1 reason:L7_REQUEST deny PUT registry.npmjs.org:443/demo-ro-probe-not-real reason=PUT /demo-ro-probe-not-real not permitted by policy]";
  assert.equal(parseDenial(allowed, "builder"), undefined);
  const denial = parseDenial(put, "builder");
  assert.deepEqual(denial, {
    at: new Date(1797724593703).toISOString(), agent: "builder",
    target: "registry.npmjs.org:443/demo-ro-probe-not-real", reason: "L7_REQUEST", binary: "PUT",
  });
  const guard = createGuard(() => 0, denial.at);
  assert.equal(guard.record(denial),
    "BLOCKED builder: PUT -> registry.npmjs.org:443/demo-ro-probe-not-real (L7_REQUEST). Work goes on.");
  for (const bad of [put + " extra", put.replace("DENIED PUT", "DENIED GET"), put.replace("https://", "ftp://"), put.replace("registry.npmjs.org/demo-ro", "registry.npmjs.org:99999999/demo-ro"),
    put.replace("registry.npmjs.org/", "evil@registry.npmjs.org/"), put.replace("/demo-ro", "/demo ro")]) {
    assert.equal(parseDenial(bad, "builder"), undefined, bad.slice(40, 120));
  }
});

test("a publish refused on the local plain-http registry (with its port) becomes one denial", () => {
  // Raw line from OpenShell 0.1.12, Fifth Eye E2E run 3 (2026-12-20), copied unchanged.
  const put = "[1797735587.051] [sandbox] [OCSF ] [ocsf] HTTP:PUT [MED] DENIED PUT http://host.openshell.internal:4873/sample-lib [policy:- engine:l7] [http_event_kind:decision request_sequence:1 reason:L7_REQUEST deny PUT host.openshell.internal:4873/sample-lib reason=PUT /sample-lib not permitted by policy]";
  assert.deepEqual(parseDenial(put, "oc-builder"), {
    at: new Date(1797735587051).toISOString(), agent: "oc-builder",
    target: "host.openshell.internal:4873/sample-lib", reason: "L7_REQUEST", binary: "PUT",
  });
  assert.equal(parseDenial(put.replace(":4873/", ":4873x/"), "oc-builder"), undefined);
});

test("a post that was not confirmed starts no quiet window, so the next retry reports again", () => {
  let time = 0;
  const guard = createGuard(() => time, at);
  const perl = parseDenial(valid, "builder");
  assert.match(guard.record(perl), /^BLOCKED builder:/);
  guard.complete(perl, false);
  time += 1;
  assert.match(guard.record(perl), /^BLOCKED builder:/, "failed post: the block is reported again");
  guard.complete(perl, true);
  time += 1;
  assert.equal(guard.record(perl), undefined, "confirmed post: quiet for the window");
});

test("reopened tails skip replay while allowing a distinct denial at the same timestamp", () => {
  const event = parseDenial(valid, "builder");
  const seen = createCursor(Date.parse(at));
  assert.equal(seen(event), true);
  assert.equal(seen({ ...event }), false);
  assert.equal(seen({ ...event, target: "example.com:8080" }), true);
  assert.equal(seen({ ...event, at: new Date(Date.parse(at) - 1).toISOString() }), false);
});

test("stream framing handles chunk boundaries and discards oversize and partial records", async () => {
  const chunks = [valid.slice(0, 49), valid.slice(49) + "\r\n" + "x".repeat(3_000),
    "y".repeat(3_000), "\n" + valid + "\npartial"];
  const observed = [];
  for await (const line of logLines(chunks)) observed.push(line);
  assert.deepEqual(observed, [valid + "\r", valid]);
});

test("posts via the NemeOS MCP chatroom tool with a fake transport fetch", async (t) => {
  const requests = [];
  t.mock.method(globalThis, "fetch", async (_url, init) => {
    const request = JSON.parse(init.body);
    requests.push(request);
    assert.equal(init.redirect, "error");
    if (request.method === "initialize") {
      return Response.json({ jsonrpc: "2.0", id: request.id, result: {
        protocolVersion: request.params.protocolVersion, capabilities: { tools: {} },
        serverInfo: { name: "fake-nemeos", version: "1" },
      } });
    }
    if (request.method === "notifications/initialized") return new Response(null, { status: 202 });
    assert.equal(request.method, "tools/call");
    return Response.json({ jsonrpc: "2.0", id: request.id, result: {
      content: [{ type: "text", text: JSON.stringify({ success: true }) }],
    } });
  });
  await postDenial(mcpEndpoint("http://127.0.0.1:8080/mcp"), "test-only", "crew", "BLOCKED builder", new AbortController().signal);
  assert.deepEqual(requests.at(-1).params, {
    name: "chatroom",
    arguments: { action: "post", args: { message: "BLOCKED builder", session: "crew" } },
  });
  assert.throws(() => mcpEndpoint("http://example.com/mcp"));
  assert.throws(() => mcpEndpoint("https://name:password@example.com/mcp"));
});
