// node --test gate/test/inspect.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { inspectPublish } from '../inspect.mjs';

const tgzA = Buffer.from('tarball A bytes');
const tgzB = Buffer.from('tarball B bytes, swapped');
const sha256 = (b) => crypto.createHash('sha256').update(b).digest('hex');

function body({ name = 'pkg', version = '1.0.0', tgz = tgzA, extra = {} } = {}) {
  const file = `${name.split('/').pop()}-${version}.tgz`;
  return {
    _id: name, name,
    versions: { [version]: { name, version, dist: {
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
