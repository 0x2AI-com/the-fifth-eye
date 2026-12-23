// The digest gate under simultaneous publishes: of many identical, approved publishes sent at the same moment, exactly one
// may pass. Starts the real gate (gate/digest-gate.mjs) on its own ports and state folder and talks to it as OpenShell
// does (gRPC). No sandbox, no registry: the registry's answers are sent by this script. Run npm ci in gate/ once before. Run: node gate/test/race.mjs
import crypto from 'node:crypto'; import fs from 'node:fs'; import os from 'node:os'; import path from 'node:path'; import zlib from 'node:zlib';
import { spawn } from 'node:child_process'; import { fileURLToPath } from 'node:url';
import grpc from '@grpc/grpc-js'; import protoLoader from '@grpc/proto-loader';
const GATE = path.join(path.dirname(fileURLToPath(import.meta.url)), '..'), PORT = 50951, HTTP = 4974, AT_ONCE = 50, ROUNDS = 20;
const hash = (a, b, enc = 'hex') => crypto.createHash(a).update(b).digest(enc);

// An npm-style tarball of pkg@1.0.0 and the publish request npm would send for it.
function entry(name, text) {
  const data = Buffer.from(text), h = Buffer.alloc(512);
  h.write(name, 0); h.write('0000644\0', 100); h.write('0000000\0', 108); h.write('0000000\0', 116);
  h.write(data.length.toString(8).padStart(11, '0') + '\0', 124); h.write('00000000000\0', 136); h.write('        ', 148); h.write('0', 156); h.write('ustar\0', 257); h.write('00', 263);
  h.write(h.reduce((a, b) => a + b, 0).toString(8).padStart(6, '0') + '\0 ', 148);
  return Buffer.concat([h, data, Buffer.alloc((512 - (data.length % 512)) % 512)]);
}
const tgz = zlib.gzipSync(Buffer.concat([entry('package/package.json', '{"name":"pkg","version":"1.0.0"}'), entry('package/index.js', 'export const a = 1;\n'), Buffer.alloc(1024)]));
const release = { name: 'pkg', version: '1.0.0', sha256: hash('sha256', tgz) };
const publish = Buffer.from(JSON.stringify({ _id: 'pkg', name: 'pkg', 'dist-tags': { latest: '1.0.0' },
  versions: { '1.0.0': { name: 'pkg', version: '1.0.0', dist: { tarball: 'http://host.openshell.internal:4873/pkg/-/pkg-1.0.0.tgz', shasum: hash('sha1', tgz), integrity: 'sha512-' + hash('sha512', tgz, 'base64') } } },
  _attachments: { 'pkg-1.0.0.tgz': { content_type: 'application/octet-stream', data: tgz.toString('base64'), length: tgz.length } } }));

const state = fs.mkdtempSync(path.join(os.tmpdir(), 'fe-race-'));
fs.writeFileSync(path.join(state, 'baked.jsonl'), JSON.stringify({ ...release, test_exit: 0, network_denials: 0, install_scripts: [] }) + '\n');
fs.writeFileSync(path.join(state, 'approvals.jsonl'), JSON.stringify({ ...release, sandbox: 'reviewer', at: new Date().toISOString() }) + '\n');
const gate = spawn(process.execPath, [path.join(GATE, 'digest-gate.mjs')], { env: { ...process.env, STATE_DIR: state, GATE_GRPC_BIND: `127.0.0.1:${PORT}`, GATE_HTTP_PORT: String(HTTP) }, stdio: 'ignore' });
const mw = grpc.loadPackageDefinition(protoLoader.loadSync('supervisor_middleware.proto', { includeDirs: [path.join(GATE, 'proto')], keepCase: true, longs: Number, enums: String, defaults: true, oneofs: true })).openshell.middleware.v1;
const creds = grpc.credentials.createInsecure(), addr = `127.0.0.1:${PORT}`;
const clients = Array.from({ length: 10 }, () => new mw.SupervisorMiddleware(addr, creds, { 'grpc.use_local_subchannel_pool': 1 }));
await new Promise((ok, no) => clients[0].waitForReady(Date.now() + 15000, (e) => (e ? no(e) : ok())));
await new Promise((r) => setTimeout(r, 500));

let n = 0;
const send = (c) => new Promise((done) => { const id = `r${n++}`; c.EvaluateHttpRequest({ context: { request_id: id, sandbox: 'reviewer' },
  target: { method: 'PUT', host: 'host.openshell.internal', port: 4873, path: '/pkg' }, headers: [{ name: 'content-type', value: 'application/json' }], body: publish },
  (e, a) => done({ id, passed: !e && a.decision === 'DECISION_ALLOW', why: e ? `error ${e.message}` : a.reason })); });
const volley = () => Promise.all(Array.from({ length: AT_ONCE }, (_, i) => send(clients[i % clients.length])));
const registrySays = (id, status) => new Promise((done, no) => { const s = new mw.HttpResponsePreReturn(addr, creds).Evaluate(); s.on('data', () => { s.end(); done(); }); s.on('error', no); s.write({ preflight: { context: { request_id: id }, status_code: status } }); });
const count = (r) => { const t = {}; for (const x of r) { const k = x.passed ? 'passed' : `refused (${x.why})`; t[k] = (t[k] ?? 0) + 1; } return Object.entries(t).map(([k, v]) => `${v} ${k}`).join(', '); };

let good = true;
try {
  let r = await volley(), won = r.filter((x) => x.passed); good &&= won.length === 1;
  console.log(`${AT_ONCE} publishes at once, the registry has not answered yet: ${count(r)}`);
  let exact = 0;
  for (let i = 0; i < ROUNDS && won.length; i++) { await registrySays(won[0].id, 500); r = await volley(); won = r.filter((x) => x.passed); if (won.length === 1) exact++; }
  good &&= exact === ROUNDS; console.log(`${ROUNDS} more rounds of ${AT_ONCE}, each after the registry answered 500: exactly one passed in ${exact} of ${ROUNDS}`);
  await registrySays(won[0].id, 201); r = await volley(); good &&= r.every((x) => !x.passed);
  console.log(`${AT_ONCE} more after the registry answered 201: ${count(r)}`);
  console.log(good ? 'PASS' : 'FAIL');
} finally { gate.kill(); setTimeout(() => { fs.rmSync(state, { recursive: true, force: true }); process.exit(good ? 0 : 1); }, 300); }
