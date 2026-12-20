// The Fifth Eye / Two-Key Release: digest gate.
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
import fs from 'node:fs';
import { inspectPublish } from './inspect.mjs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const GRPC_BIND = process.env.GATE_GRPC_BIND || '0.0.0.0:50051';
const HTTP_PORT = Number(process.env.GATE_HTTP_PORT || 4874);
const HTTP_HOST = process.env.GATE_HTTP_HOST || '0.0.0.0';
const APPROVALS = process.env.GATE_APPROVALS || '/root/twokey/state/approvals.jsonl';
const BAKED = process.env.GATE_BAKED || '/root/twokey/state/baked.jsonl';
const LOG = process.env.GATE_LOG || '/root/twokey/state/gate.log';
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
  return loadApprovals().some(same(name, version, sha256));
}
// The Builder's bytes: written by the host bake step (up.sh), never by a sandbox.
function isBuilderBytes(name, version, sha256) {
  return readJsonl(BAKED).some(same(name, version, sha256));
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
    const target = `${t.method} ${t.host}:${t.port}${t.path}`;
    const readOnly = t.method === 'GET' || t.method === 'HEAD';
    const approve = t.method === 'POST' && t.port === HTTP_PORT && t.path === '/approve';
    if (readOnly || approve) {
      log(`PASS ${target} sandbox=${who}`);
      cb(null, ALLOW);
      return;
    }
    if (t.method !== 'PUT' || t.port === HTTP_PORT) {
      // Unpublish (DELETE), dist-tag edits and anything else the policy let
      // through: the gate only ever releases an approved tarball.
      log(`REJECT ${target} sandbox=${who} bin=${bin} why=method_not_release`);
      cb(null, deny('digest_not_approved', 'not a release', { why: 'method_not_release' }));
      return;
    }
    const body = Buffer.from(r.body || []);
    const p = inspectPublish(body, t.path);
    const id = `${p.name || '?'} ${p.version || '?'} ${p.sha256 || '-'}`;
    if (!p.ok) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} why=${p.why}`);
      cb(null, deny('digest_not_approved', p.why, { why: p.why }));
      return;
    }
    if (!isBuilderBytes(p.name, p.version, p.sha256)) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} why=not_builder_bytes`);
      cb(null, deny('digest_not_approved', 'not the builder tarball', { sha256: p.sha256 }));
      return;
    }
    if (!isApproved(p.name, p.version, p.sha256)) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} why=not_approved`);
      cb(null, deny('digest_not_approved', 'not approved', { sha256: p.sha256 }));
      return;
    }
    if (isUsed(p.name, p.version)) {
      log(`REJECT ${id} sandbox=${who} bin=${bin} why=already_released`);
      cb(null, deny('digest_not_approved', 'already released', { sha256: p.sha256 }));
      return;
    }
    markUsed(p.name, p.version, p.sha256);
    log(`ACCEPT ${id} sandbox=${who} bin=${bin}`);
    cb(null, ALLOW);
  },
  EvaluateWebSocketSession(call) {
    call.end();
  },
};

const server = new grpc.Server({
  'grpc.max_receive_message_length': 5 * 1024 * 1024,
  'grpc.max_send_message_length': 5 * 1024 * 1024,
});
server.addService(mw.SupervisorMiddleware.service, handlers);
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
    const row = { name, version, sha256, at: new Date().toISOString() };
    fs.appendFileSync(APPROVALS, JSON.stringify(row) + '\n');
    log(`APPROVE ${name} ${version} ${sha256} from ${req.socket.remoteAddress}`);
    send(201, { approved: true, ...row });
  });
}).listen(HTTP_PORT, HTTP_HOST, () => log(`approve endpoint listening ${HTTP_HOST}:${HTTP_PORT}`));
