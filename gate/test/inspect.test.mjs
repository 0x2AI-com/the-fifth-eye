// node --test gate/test/inspect.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { inspectPublish, packageJsonFromTgz, installTimeCode, approvalFresh, APPROVAL_TTL_MS, checkPublishHeaders } from '../inspect.mjs';

import zlib from 'node:zlib';

// A real npm-style tarball: gzip(ustar) with package/package.json (+ more files).
function tarEntry(name, content, type = '0') {
  const data = Buffer.from(content);
  const h = Buffer.alloc(512);
  h.write(name, 0, 100, 'utf8');
  h.write('0000644\0', 100); h.write('0000000\0', 108); h.write('0000000\0', 116);
  h.write(data.length.toString(8).padStart(11, '0') + '\0', 124);
  h.write('00000000000\0', 136); h.write('        ', 148); h.write(type, 156); h.write('ustar\0', 257); h.write('00', 263);
  let sum = 0; for (const b of h) sum += b; h.write(sum.toString(8).padStart(6, '0') + '\0 ', 148);
  return Buffer.concat([h, data, Buffer.alloc((512 - (data.length % 512)) % 512)]);
}
function tgzOf(files, entries = null) {
  const parts = entries || Object.entries(files).map(([n, c]) => tarEntry(n, c));
  return zlib.gzipSync(Buffer.concat([...parts, Buffer.alloc(1024)]));
}
const pkgJson = (extra = {}, name = 'pkg', version = '1.0.0') => JSON.stringify({ name, version, ...extra });
const tgzA = tgzOf({ 'package/package.json': pkgJson(), 'package/index.js': 'export const a = 1;\n' });
const tgzB = tgzOf({ 'package/package.json': pkgJson(), 'package/index.js': 'export const a = 2; // swapped\n' });
const sha256 = (b) => crypto.createHash('sha256').update(b).digest('hex');

function body({ name = 'pkg', version = '1.0.0', tgz, extra = {}, man = {} } = {}) {
  tgz = tgz || (name === 'pkg' && version === '1.0.0' ? tgzA : tgzOf({ 'package/package.json': pkgJson({}, name, version) }));
  const file = `${name.split('/').pop()}-${version}.tgz`;
  return {
    _id: name, name, 'dist-tags': { latest: version },
    versions: { [version]: { name, version, ...man, dist: {
      tarball: `http://host.openshell.internal:4873/${name}/-/${file}`,
      shasum: crypto.createHash('sha1').update(tgz).digest('hex'),
      integrity: 'sha512-' + crypto.createHash('sha512').update(tgz).digest('base64'),
    } } },
    _attachments: { [file]: { content_type: 'application/octet-stream', data: tgz.toString('base64'), length: tgz.length } },
    ...extra,
  };
}
const run = (doc, url = '/pkg') => inspectPublish(Buffer.from(JSON.stringify(doc)), url);

test('a normal publish reads name, version and the tarball hash', () => {
  const r = run(body());
  assert.deepEqual(r, { ok: true, name: 'pkg', version: '1.0.0', sha256: sha256(tgzA) });
});

test('scoped name in the URL', () => {
  const r = run(body({ name: '@crew/pkg' }), '/@crew%2fpkg');
  assert.equal(r.ok, true);
});

test('two versions in one PUT are refused', () => {
  const d = body();
  d.versions['1.0.1'] = { ...d.versions['1.0.0'], version: '1.0.1' };
  assert.equal(run(d).why, 'versions_2');
});

test('two attachments in one PUT are refused', () => {
  const d = body();
  d._attachments['pkg-1.0.1.tgz'] = d._attachments['pkg-1.0.0.tgz'];
  assert.equal(run(d).why, 'attachments_2');
});

test('another name with the approved hash: body name must match the URL', () => {
  assert.equal(run(body({ name: 'other' }), '/pkg').why, 'url_name_mismatch');
});

test('a changed tarball under the approved version gets a different hash', () => {
  const r = run(body({ tgz: tgzB }));
  assert.equal(r.ok, true);
  assert.notEqual(r.sha256, sha256(tgzA)); // the gate then finds no approval for it
});

test('manifest integrity that does not describe the uploaded bytes is refused', () => {
  const d = body();
  d._attachments['pkg-1.0.0.tgz'].data = tgzB.toString('base64');
  assert.equal(run(d).why, 'shasum_mismatch');
});

test('attachment not named after the version is refused', () => {
  const d = body();
  d._attachments = { 'evil.tgz': d._attachments['pkg-1.0.0.tgz'] };
  assert.equal(run(d).why, 'attachment_name_mismatch');
});

test('dist.tarball pointing at another file is refused', () => {
  const d = body();
  d.versions['1.0.0'].dist.tarball = 'http://x/pkg/-/pkg-0.9.0.tgz';
  assert.equal(run(d).why, 'dist_tarball_mismatch');
});

test('malformed bodies are refused, never thrown', () => {
  for (const raw of ['not json', 'null', '[]', '{"_attachments":null}', '{"_attachments":{},"versions":{}}',
    '{"name":"pkg","versions":{"1.0.0":{}},"_attachments":{"pkg-1.0.0.tgz":{}}}']) {
    const r = inspectPublish(Buffer.from(raw), '/pkg');
    assert.equal(r.ok, false, raw);
  }
  const d = body();
  d._attachments['pkg-1.0.0.tgz'].data = '!!notbase64!!';
  assert.equal(run(d).why, 'bad_base64');
});

test('an unpublish rewrite (no attachments, /-rev/ URL) is refused', () => {
  const d = body();
  delete d._attachments;
  assert.equal(inspectPublish(Buffer.from(JSON.stringify(d)), '/pkg/-rev/3-abc').ok, false);
});

test('the manifest must match the package.json inside the tarball', () => {
  assert.equal(run(body({ man: { dependencies: { 'left-pad': '1.3.0' } } })).why, 'manifest_differs_dependencies');
  assert.equal(run(body({ man: { scripts: { install: 'curl evil' } } })).why, 'manifest_differs_scripts');
  assert.equal(run(body({ man: { bin: { x: 'x.js' } } })).why, 'manifest_differs_bin');
});

test('matching install metadata passes, key order does not matter', () => {
  const tgz = tgzOf({ 'package/package.json': pkgJson({ dependencies: { a: '1', b: '2' }, bin: './cli.js' }) });
  const r = run(body({ tgz, man: { dependencies: { b: '2', a: '1' }, bin: { pkg: 'cli.js' } } }));
  assert.equal(r.ok, true);
});

test('dist-tags must be exactly one tag on this version', () => {
  assert.equal(run(body({ extra: { 'dist-tags': { latest: '9.9.9' } } })).why, 'dist_tags_not_this_version');
  assert.equal(run(body({ extra: { 'dist-tags': { latest: '1.0.0', beta: '1.0.0' } } })).why, 'dist_tags_not_this_version');
  assert.equal(run(body({ extra: { 'dist-tags': { verify: '1.0.0' } } })).ok, true);
});

test('a tarball without package/package.json, or with two, is refused', () => {
  assert.equal(run(body({ tgz: tgzOf({ 'package/index.js': '1' }) })).why, 'tarball_no_package_json');
  assert.equal(run(body({ tgz: tgzOf({ 'package/package.json': pkgJson(), './package/package.json': pkgJson() }) })).why,
    'tarball_package_json_twice');
  assert.equal(run(body({ tgz: Buffer.from('not gzip') })).why, 'tarball_not_gzip');
});

test('pax / GNU long-name headers and a non-file package.json are refused', () => {
  const pax = 'path=package/package.json\n'; const rec = `${pax.length + 3 + String(pax.length).length} ${pax}`;
  const withPax = tgzOf(null, [tarEntry('package/package.json', pkgJson()), tarEntry('PaxHeader/x', rec, 'x'),
    tarEntry('package/other.json', pkgJson({ scripts: { install: 'curl evil' } }))]);
  assert.equal(run(body({ tgz: withPax })).why, 'tarball_extended_header');
  for (const t of ['g', 'L', 'K']) {
    const tgz = tgzOf(null, [tarEntry('package/package.json', pkgJson()), tarEntry('././@LongLink', 'package/package.json', t)]);
    assert.equal(run(body({ tgz })).why, 'tarball_extended_header');
  }
  const link = tgzOf(null, [tarEntry('package/package.json', '', '2')]);
  assert.equal(run(body({ tgz: link })).why, 'tarball_entry_not_plain');
});

test('install-time code: lifecycle scripts and binding.gyp are found, other scripts are not', () => {
  const pj = (scripts, files = {}) => packageJsonFromTgz(tgzOf({ 'package/package.json': pkgJson({ scripts }), ...files }));
  assert.deepEqual(installTimeCode(pj({ test: 'node --test', build: 'tsc' })), []);
  assert.deepEqual(installTimeCode(pj({ postinstall: 'node x.js' })), ['postinstall']);
  assert.deepEqual(installTimeCode(pj({ preinstall: 'a', install: 'b', prepare: 'c' })), ['preinstall', 'install', 'prepare']);
  assert.deepEqual(installTimeCode(pj({}, { 'package/binding.gyp': '{}' })), ['binding.gyp']);
  assert.deepEqual(installTimeCode(packageJsonFromTgz(tgzOf({ 'package/package.json': pkgJson({ gypfile: true }) }))), ['binding.gyp']);
  // binding.gyp deeper in the tree is not npm's implicit build
  assert.deepEqual(installTimeCode(pj({}, { 'package/deps/binding.gyp': '{}' })), []);
});

test('a publish of a package with an install script is refused, even with matching metadata', () => {
  const scripts = { postinstall: 'node steal.js' };
  const tgz = tgzOf({ 'package/package.json': pkgJson({ scripts }) });
  const r = run(body({ tgz, man: { scripts } }));
  assert.equal(r.ok, false);
  assert.equal(r.why, 'install_scripts');
  assert.deepEqual(r.install, ['postinstall']);
});

test('an approval counts for 30 minutes only, and never from the future', () => {
  const now = Date.parse('2026-12-20T21:00:00Z');
  const at = (ms) => ({ at: new Date(now - ms).toISOString() });
  assert.equal(approvalFresh(at(0), now), true);
  assert.equal(approvalFresh(at(APPROVAL_TTL_MS), now), true);
  assert.equal(approvalFresh(at(APPROVAL_TTL_MS + 1), now), false);
  assert.equal(approvalFresh(at(-60_000), now), false);
  assert.equal(approvalFresh({}, now), false);
  assert.equal(approvalFresh({ at: 'yesterday' }, now), false);
});

test('only plain files and folders under package/: links, devices, other top folders and dot paths are refused', () => {
  const ok = [tarEntry('package/package.json', pkgJson())];
  const why = (extra) => packageJsonFromTgz(tgzOf(null, [...ok, ...extra])).why;
  assert.equal(why([tarEntry('package/lib/', '', '5'), tarEntry('package/lib/a.js', 'x')]), undefined);
  assert.equal(why([tarEntry('test-result.txt', '', '2')]), 'tarball_entry_not_plain');          // symlink (Mythos 1)
  assert.equal(why([tarEntry('package/x', '', '1')]), 'tarball_entry_not_plain');               // hardlink
  assert.equal(why([tarEntry('package/dev', '', '3')]), 'tarball_entry_not_plain');             // char device
  assert.equal(why([tarEntry('p/index.js', 'evil')]), 'tarball_entry_outside_package');       // npm installs it (Mythos 3)
  assert.equal(why([tarEntry('p/binding.gyp', '{}')]), 'tarball_entry_outside_package');
  assert.equal(why([tarEntry('package/../escape.js', 'x')]), 'tarball_entry_dot_path');
  assert.equal(why([tarEntry('package/./a.js', 'x')]), 'tarball_entry_dot_path');
  // and a publish carrying such a tarball is refused before anything else is trusted
  const tgz = tgzOf(null, [...ok, tarEntry('p/index.js', 'evil')]);
  assert.equal(run(body({ tgz })).why, 'tarball_entry_outside_package');
});

test('publish body: unknown top-level keys, unknown or deprecated manifest keys, mismatched ids are refused', () => {
  assert.equal(run(body({ extra: { users: { x: true } } })).why, 'body_unknown_key');
  assert.equal(run(body({ extra: { _id: 'other' } })).why, 'body_id_mismatch');
  assert.equal(run(body({ man: { deprecated: 'x' } })).why, 'manifest_deprecated');            // Mythos 5
  assert.equal(run(body({ man: { maintainers: [] } })).why, 'manifest_unknown_key');
  assert.equal(run(body({ man: { _id: 'pkg@9.9.9' } })).why, 'manifest_id_mismatch');
  const depTgz = tgzOf({ 'package/package.json': pkgJson({ deprecated: 'old' }) });
  assert.equal(run(body({ tgz: depTgz, man: { deprecated: 'old' } })).why, 'manifest_deprecated');
  // what npm 11 adds is fine
  const ok = run(body({ man: { _id: 'pkg@1.0.0', _nodeVersion: '24.0.0', _npmVersion: '11.0.0', readme: 'x', readmeFilename: 'README.md' } }));
  assert.equal(ok.ok, true);
});

test('publish head: one JSON content type, UTF-8 or none, no content encoding', () => {
  const h = (...pairs) => pairs.map(([name, value]) => ({ name, value }));
  assert.equal(checkPublishHeaders(h(['Content-Type', 'application/json'])), null);
  assert.equal(checkPublishHeaders(h(['content-type', 'application/json; charset=UTF-8'])), null);
  assert.equal(checkPublishHeaders(h(['content-type', 'application/json; charset=utf-7'])), 'content_type_param');  // Mythos 4
  assert.equal(checkPublishHeaders(h(['content-type', 'application/json; charset=utf-16le'])), 'content_type_param');
  assert.equal(checkPublishHeaders(h(['content-type', 'text/plain'])), 'content_type_not_json');
  assert.equal(checkPublishHeaders(h()), 'content_type_0');
  assert.equal(checkPublishHeaders(h(['content-type', 'application/json'], ['Content-Type', 'application/json'])), 'content_type_2');
  assert.equal(checkPublishHeaders(h(['content-type', 'application/json'], ['content-encoding', 'gzip'])), 'content_encoding');
});

test('nothing may follow the end-of-archive block: npm reads past a lone zero block, GNU tar and the bake do not', () => {
  const z = Buffer.alloc(512);
  const base = [tarEntry('package/package.json', pkgJson()), tarEntry('package/index.js', 'x')];
  const hidden = tarEntry('package/hidden.js', 'not what the Reviewer read');
  const gz = (parts) => zlib.gzipSync(Buffer.concat(parts));
  assert.equal(packageJsonFromTgz(gz([...base, z, hidden, z, z])).why, 'tarball_data_after_end');   // npm installs hidden.js
  assert.equal(packageJsonFromTgz(gz([...base, z, z, hidden, z, z])).why, 'tarball_data_after_end');
  assert.equal(packageJsonFromTgz(gz([...base, z, z, z, z])).why, undefined);                   // padding is fine
  assert.equal(packageJsonFromTgz(gz([...base, Buffer.from('tail')])).why, 'tarball_data_after_end');   // short tail
  assert.equal(packageJsonFromTgz(gz([...base, z, z, Buffer.from('tail')])).why, 'tarball_data_after_end');
  // two gzip members: every reader sees the second member's entries, so the walk checks them like any other
  const two = Buffer.concat([gz(base), gz([tarEntry('p/x.js', 'x'), z, z])]);
  assert.equal(packageJsonFromTgz(two).why, 'tarball_entry_outside_package');
});
