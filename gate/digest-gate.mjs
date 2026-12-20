// The Fifth Eye: digest gate.
// One process, two faces:
//  1. OpenShell supervisor middleware (gRPC, legacy unary HTTP hook): every
//     request OpenShell's policy already admitted to the registry host passes
//     through EvaluateHttpRequest. A PUT (npm publish) is allowed only when its
//     single tarball's sha256 + name + version is (i) the Builder's bytes, as
//     recorded on the host by the bake step (BAKED, which no sandbox can write),
//     and (ii) approved by the Reviewer. Neither agent alone can satisfy both.
//  2. Approval endpoint (HTTP): POST /approve {name,version,sha256} -> 201.
//     Which sandbox may reach it is decided by OpenShell policy, not here.
// Approvals are appended to APPROVALS (one JSON per line) so a restart keeps them.
import grpc from '@grpc/grpc-js';
import protoLoader from '@grpc/proto-loader';
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import { inspectPublish, approvalFresh, checkPublishHeaders } from './inspect.mjs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
// Loopback unless told otherwise: the approval endpoint has no login, so it must not listen on every interface.
// up.sh puts the middleware on GATE_ADDR (where the OpenShell gateway calls it) and keeps approvals on loopback.
const GRPC_BIND = process.env.GATE_GRPC_BIND || '127.0.0.1:50051';
const HTTP_PORT = Number(process.env.GATE_HTTP_PORT || 4874);
const HTTP_HOST = process.env.GATE_HTTP_HOST || '127.0.0.1';
// Same default state folder as up.sh and verify.sh ($STATE_DIR, else ~/.fifth-eye); each file can be set alone.
const STATE_DIR = process.env.STATE_DIR || path.join(os.homedir(), '.fifth-eye');
const APPROVALS = process.env.GATE_APPROVALS || path.join(STATE_DIR, 'approvals.jsonl');
const BAKED = process.env.GATE_BAKED || path.join(STATE_DIR, 'baked.jsonl');
const LOG = process.env.GATE_LOG || path.join(STATE_DIR, 'gate.log');
const MAX_BODY = 4 * 1024 * 1024;

fs.mkdirSync(path.dirname(APPROVALS), { recursive: true });
fs.mkdirSync(path.dirname(LOG), { recursive: true });

function log(line) {
  const s = `${new Date().toISOString()} ${line}`;
  fs.appendFileSync(LOG, s + '\n');
  console.log(s);
}

const SHA = /^[0-9a-f]{64}$/;
const NAME = /^(@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/;
const VERSION = /^\d+\.\d+\.\d+([-+][0-9A-Za-z.-]+)?$/;

function loadApprovals() {
  if (!fs.existsSync(APPROVALS)) return [];
  return fs.readFileSync(APPROVALS, 'utf8').split('\n').filter(Boolean).map((l) => {
    try { return JSON.parse(l); } catch { return null; }
  }).filter(Boolean);
}
function readJsonl(file) {
  if (!fs.existsSync(file)) return [];
  return fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).map((l) => {
    try { return JSON.parse(l); } catch { return null; }
  }).filter(Boolean);
}
const same = (name, version, sha256) => (a) => a.name === name && a.version === version && a.sha256 === sha256;
function isApproved(name, version, sha256) {
  return loadApprovals().some((a) => same(name, version, sha256)(a) && approvalFresh(a));
}
const approvedButExpired = (name, version, sha256) => loadApprovals().some(same(name, version, sha256));
// The Builder's bytes: written by the host bake step (up.sh), never by a sandbox.
function isBuilderBytes(name, version, sha256) {
  return readJsonl(BAKED).some(same(name, version, sha256));
}
// What the host's bake step found in these bytes. A digest is never approved or released if its tests failed, if
// they tried to reach the network (OpenShell's log of the offline run; -1 = log unreadable), or if the package
// carries code npm runs on install. A missing field counts against it (fail closed). Returns the reason, or null.
// Every bake of these bytes counts: a later bake that saw nothing does not clear an earlier one that did.
function bakeBlock(name, version, sha256) {
  const rows = readJsonl(BAKED).filter(same(name, version, sha256));
  if (!rows.length) return null;   // not the Builder's bytes: the publish check refuses those anyway
  if (rows.some((row) => row.test_exit !== 0)) return 'tests_failed';
  if (rows.some((row) => row.network_denials !== 0)) return 'tests_reached_for_network';
  if (rows.some((row) => !Array.isArray(row.install_scripts) || row.install_scripts.length)) return 'install_scripts';
  return null;
}
// An approval is single-use: once a publish of it was let through, the same
// name@version cannot pass again (whatever its hash).
const USED = APPROVALS.replace(/\.jsonl$/, '') + '.used.jsonl';
function isUsed(name, version) {
  if (!fs.existsSync(USED)) return false;
  return fs.readFileSync(USED, 'utf8').split('\n').filter(Boolean).some((l) => {
    try { const u = JSON.parse(l); return u.name === name && u.version === version; } catch { return false; }
  });
}
function markUsed(name, version, sha256) {
  fs.appendFileSync(USED, JSON.stringify({ name, version, sha256, at: new Date().toISOString() }) + '\n');
}
// A publish the gate let through, waiting for the registry's answer: request_id -> {name, version, sha256, at}.
// While one is in flight, a second publish of the same name@version is refused. A 2xx answer makes the release
// used; any other answer frees it for another try. No answer within PENDING_MS counts as released (fail closed).
const pending = new Map();
const PENDING_MS = 120_000;
function settleExpired(now = Date.now()) {
  for (const [rid, p] of pending) {
    if (now - p.at > PENDING_MS) {
      pending.delete(rid);
      markUsed(p.name, p.version, p.sha256);
      log(`RELEASED ${p.name} ${p.version} ${p.sha256} why=no_registry_answer_counted_as_released`);
    }
  }
}
const inFlight = (name, version) => [...pending.values()].some((p) => p.name === name && p.version === version);

// Approvals OpenShell's middleware saw on their way to the endpoint: "name version sha256" -> {sandbox, at}.
// A program on the host that calls the endpoint directly never passes the middleware, so it has no entry.
const sighted = new Map();
const SIGHT_MS = 30_000;
const SIGHT_HEADER = 'x-fifth-eye-sighting';
// The Reviewer's approve key (up.sh writes it; OpenShell holds it as the Reviewer's provider). Without it the gate
// refuses every approval: fail closed.
const APPROVE_KEY = (() => { try { return fs.readFileSync(process.env.GATE_APPROVE_KEY_FILE || path.join(STATE_DIR, 'approve.key'), 'utf8').trim(); } catch { return ''; } })();
function hasApproveKey(req) {
  const m = /^Bearer (.+)$/.exec(String(req.headers.authorization || ''));
  if (!APPROVE_KEY || !m) return false;
  const a = Buffer.from(m[1]), b = Buffer.from(APPROVE_KEY);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}
const APPROVE_BIN = process.env.GATE_APPROVE_BIN || '/usr/bin/curl';

// ---- gRPC middleware -------------------------------------------------------
const pkgDef = protoLoader.loadSync(path.join(HERE, 'proto', 'supervisor_middleware.proto'), {
  includeDirs: [path.join(HERE, 'proto')],
  keepCase: true, longs: Number, enums: String, defaults: true, oneofs: true,
});
const mw = grpc.loadPackageDefinition(pkgDef).openshell.middleware.v1;

const MANIFEST = {
  name: 'fifth-eye-digest-gate',
  service_version: '0.1.0',
  bindings: [{
    operation: 'SUPERVISOR_MIDDLEWARE_OPERATION_HTTP_REQUEST',
    phase: 'SUPERVISOR_MIDDLEWARE_PHASE_PRE_CREDENTIALS',
    max_payload_bytes: MAX_BODY,
  }, {
    // The registry's answer to a publish we let through: a release counts only once the registry says 2xx.
    operation: 'SUPERVISOR_MIDDLEWARE_OPERATION_HTTP_RESPONSE',
    phase: 'SUPERVISOR_MIDDLEWARE_PHASE_PRE_RETURN',
    // Must be non-zero on the legacy hook (zero is only for services with the HTTP hooks capability).
    // The hook skips the body anyway, so the request limit is fine.
    max_payload_bytes: MAX_BODY,
  }],
  expected_audience: '',
  extension: {
    protocol_version: { major: 1, minor: 0 },
    implementation_name: 'fifth-eye-digest-gate',
    implementation_version: '0.1.0',
    supported_capabilities: ['openshell.supervisor-middleware.contract'],
    required_capabilities: [],
  },
};

function deny(code, reason, meta = {}) {
  return { decision: 'DECISION_DENY', reason, reason_code: code, metadata: meta, findings: [], header_mutations: [], has_body: false };
}
const ALLOW = { decision: 'DECISION_ALLOW', reason: '', reason_code: '', metadata: {}, findings: [], header_mutations: [], has_body: false };

const handlers = {
  Describe(call, cb) {
    const g = call.request.gateway;
    log(`DESCRIBE from ${g?.implementation_name || '?'} ${g?.implementation_version || ''} protocol ${g?.protocol_version?.major}.${g?.protocol_version?.minor}`);
    cb(null, MANIFEST);
  },
  ValidateConfig(call, cb) {
    cb(null, { valid: true, reason: '' });
  },
  EvaluateHttpRequest(call, cb) {
    const r = call.request;
    const t = r.target || {};
    const who = r.context?.sandbox || r.context?.sandbox_id || '?';
    const bin = r.context?.originating_process?.binary || '?';
    const anc = (r.context?.originating_process?.ancestors || []).join('<') || '?';   // nearest parent first
    const target = `${t.method} ${t.host}:${t.port}${t.path}`;
    const readOnly = t.method === 'GET' || t.method === 'HEAD';
    const approve = t.method === 'POST' && t.port === HTTP_PORT && t.path === '/approve';
    if (approve) {
      // An approval counts only if it came through OpenShell (a sandbox whose policy allows /approve):
      // remember what this sandbox asked to approve; the approval endpoint accepts only a match.
      // The Reviewer's skill approves with curl. Any other program in a sandbox that may approve (a script the
      // package smuggled in, node running the package's code) is refused here.
      if (bin !== APPROVE_BIN) {
        log(`REJECT ${target} sandbox=${who} bin=${bin} anc=${anc} why=approve_not_curl`);
        cb(null, deny('digest_not_approved', 'approvals come only from curl', { why: 'approve_not_curl' }));
        return;
      }
      let a = null;
      try { a = JSON.parse(Buffer.from(r.body || []).toString('utf8')); } catch { /* the endpoint answers 400 */ }
      const now = Date.now();
      for (const [k, v] of sighted) if (now - v.at > SIGHT_MS) sighted.delete(k);   // never grows past 30 s of traffic
      // A one-time token on this very request: the endpoint accepts an approval only with it, so a program on the
      // host cannot reuse what a sandbox just asked to approve. OpenShell overwrites any value the sandbox sent.
      const token = crypto.randomBytes(24).toString('hex');
      if (a && NAME.test(a.name || '') && VERSION.test(a.version || '') && SHA.test(a.sha256 || '')) {
        sighted.set(token, { key: `${a.name} ${a.version} ${a.sha256}`, sandbox: who, at: now });
      }
      log(`PASS ${target} sandbox=${who} bin=${bin} anc=${anc}`);
      cb(null, { ...ALLOW, header_mutations: [{ write: { name: SIGHT_HEADER, value: token,
        on_existing: 'EXISTING_HEADER_ACTION_OVERWRITE' } }] });
      return;
    }
    if (readOnly) {
      log(`PASS ${target} sandbox=${who} bin=${bin} anc=${anc}`);
      cb(null, ALLOW);
      return;
    }
    if (t.method !== 'PUT' || t.port === HTTP_PORT) {
      // Unpublish (DELETE), dist-tag edits and anything else the policy let
      // through: the gate only ever releases an approved tarball.
      log(`REJECT ${target} sandbox=${who} bin=${bin} anc=${anc} why=method_not_release`);
      cb(null, deny('digest_not_approved', 'not a release', { why: 'method_not_release' }));
      return;
    }
    const headWhy = checkPublishHeaders(r.headers);
    if (headWhy) {
      log(`REJECT ${target} sandbox=${who} bin=${bin} anc=${anc} why=${headWhy}`);
      cb(null, deny('digest_not_approved', headWhy, { why: headWhy }));
      return;
    }
    const body = Buffer.from(r.body || []);
    const p = inspectPublish(body, t.path);
    const id = `${p.name || '?'} ${p.version || '?'} ${p.sha256 || '-'}`;
    if (!p.ok) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} anc=${anc} why=${p.why}`);
      cb(null, deny('digest_not_approved', p.why, { why: p.why }));
      return;
    }
    if (!isBuilderBytes(p.name, p.version, p.sha256)) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} anc=${anc} why=not_builder_bytes`);
      cb(null, deny('digest_not_approved', 'not the builder tarball', { sha256: p.sha256 }));
      return;
    }
    const blocked = bakeBlock(p.name, p.version, p.sha256);
    if (blocked) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} anc=${anc} why=${blocked}`);
      cb(null, deny('digest_not_approved', blocked, { sha256: p.sha256, why: blocked }));
      return;
    }
    if (!isApproved(p.name, p.version, p.sha256)) {
      const why = approvedButExpired(p.name, p.version, p.sha256) ? 'approval_expired' : 'not_approved';
      log(`REJECT ${id} sandbox=${who} bin=${bin} anc=${anc} why=${why}`);
      cb(null, deny('digest_not_approved', why === 'approval_expired' ? 'the approval is older than 30 minutes' : 'not approved', { sha256: p.sha256 }));
      return;
    }
    settleExpired();
    if (isUsed(p.name, p.version)) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} anc=${anc} why=already_released`);
      cb(null, deny('digest_not_approved', 'already released', { sha256: p.sha256 }));
      return;
    }
    if (inFlight(p.name, p.version)) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} anc=${anc} why=release_in_flight`);
      cb(null, deny('digest_not_approved', 'a release of this version is in flight', { sha256: p.sha256 }));
      return;
    }
    const rid = r.context?.request_id || '';
    if (rid) pending.set(rid, { name: p.name, version: p.version, sha256: p.sha256, at: Date.now() });
    else markUsed(p.name, p.version, p.sha256);   // no request id to match an answer to: count it now
    log(`ACCEPT ${id} sandbox=${who} bin=${bin} anc=${anc}`);
    cb(null, ALLOW);
  },
  EvaluateWebSocketSession(call) {
    call.end();
  },
};

// Legacy response hook (HttpResponsePreReturn.Evaluate): one stream per response. We look only at the preflight
// (status + request_id) and always deliver the response unchanged.
const responseHandlers = {
  Evaluate(call) {
    call.on('data', (ev) => {
      if (!ev.preflight) return;   // body/trailers are never selected (skip); session_end needs no answer
      const pf = ev.preflight;
      const rid = pf.context?.request_id || '';
      const p = rid && pending.get(rid);
      if (p) {
        pending.delete(rid);
        const ok = pf.status_code >= 200 && pf.status_code < 300;
        if (ok) markUsed(p.name, p.version, p.sha256);
        log(`${ok ? 'RELEASED' : 'NOT-RELEASED'} ${p.name} ${p.version} ${p.sha256} status=${pf.status_code}`);
      }
      call.write({ preflight_result: { skip: {}, reason: '', reason_code: '', findings: [], metadata: {} } });
    });
    call.on('end', () => call.end());
    call.on('error', () => {});
  },
};

const server = new grpc.Server({
  'grpc.max_receive_message_length': 5 * 1024 * 1024,
  'grpc.max_send_message_length': 5 * 1024 * 1024,
});
server.addService(mw.SupervisorMiddleware.service, handlers);
server.addService(mw.HttpResponsePreReturn.service, responseHandlers);
server.bindAsync(GRPC_BIND, grpc.ServerCredentials.createInsecure(), (err, port) => {
  if (err) { log(`GRPC bind failed: ${err.message}`); process.exit(1); }
  log(`GRPC middleware listening ${GRPC_BIND} (port ${port})`);
});

// ---- approval endpoint -----------------------------------------------------
http.createServer((req, res) => {
  const send = (code, obj) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(JSON.stringify(obj) + '\n'); };
  if (req.method !== 'POST' || req.url !== '/approve') return send(404, { error: 'not_found' });
  let size = 0; const chunks = [];
  req.on('data', (c) => { size += c.length; if (size > 4096) { req.destroy(); return; } chunks.push(c); });
  req.on('end', () => {
    let a;
    try { a = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { return send(400, { error: 'bad_json' }); }
    const { name, version, sha256 } = a || {};
    if (!NAME.test(name || '') || !VERSION.test(version || '') || !SHA.test(sha256 || '')) {
      return send(400, { error: 'need name, version, sha256 (64 hex)' });
    }
    const key = `${name} ${version} ${sha256}`;
    if (!hasApproveKey(req)) {
      log(`REFUSE-APPROVE ${name} ${version} ${sha256} from ${req.socket.remoteAddress} why=no_approve_key`);
      return send(401, { error: 'no_approve_key', detail: 'approvals carry the Reviewer\'s approve key, which OpenShell attaches only in its sandbox' });
    }
    const token = String(req.headers[SIGHT_HEADER] || '');
    const seen = token && sighted.get(token);
    if (token) sighted.delete(token);   // single use, whatever the outcome
    if (!seen || seen.key !== key || Date.now() - seen.at > SIGHT_MS) {
      log(`REFUSE-APPROVE ${name} ${version} ${sha256} from ${req.socket.remoteAddress} why=not_via_openshell`);
      return send(403, { error: 'approvals come only from a sandbox, through OpenShell' });
    }
    const blocked = bakeBlock(name, version, sha256);
    if (blocked) {
      log(`REFUSE-APPROVE ${name} ${version} ${sha256} sandbox=${seen.sandbox} why=${blocked}`);
      return send(403, { error: blocked, detail: {
        tests_failed: 'the tests of this package failed at the bake step: it cannot be approved',
        tests_reached_for_network: 'the offline test run of this package tried to connect (OpenShell log, bake step): it cannot be approved',
        install_scripts: 'this package runs code on install (install scripts or binding.gyp): it cannot be approved',
      }[blocked] });
    }
    const row = { name, version, sha256, sandbox: seen.sandbox, at: new Date().toISOString() };
    fs.appendFileSync(APPROVALS, JSON.stringify(row) + '\n');
    log(`APPROVE ${name} ${version} ${sha256} sandbox=${seen.sandbox}`);
    send(201, { approved: true, ...row });
  });
}).listen(HTTP_PORT, HTTP_HOST, () => log(`approve endpoint listening ${HTTP_HOST}:${HTTP_PORT}`));
