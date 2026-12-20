// Pure check of one npm publish body (no I/O), so it can be unit-tested.
// Returns {ok:true, name, version, sha256} or {ok:false, why, ...what was read}.
import crypto from 'node:crypto';

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

export function inspectPublish(buf, urlPath) {
  let doc;
  try { doc = JSON.parse(Buffer.from(buf).toString('utf8')); } catch { return { ok: false, why: 'body_not_json' }; }
  if (!isObj(doc)) return { ok: false, why: 'body_not_object' };
  if (!isObj(doc._attachments)) return { ok: false, why: 'attachments_0' };
  if (!isObj(doc.versions)) return { ok: false, why: 'versions_0' };
  const atts = Object.keys(doc._attachments);
  const vers = Object.keys(doc.versions);
  if (atts.length !== 1) return { ok: false, why: `attachments_${atts.length}` };
  if (vers.length !== 1) return { ok: false, why: `versions_${vers.length}` };

  const name = doc.name;
  const version = vers[0];
  if (typeof name !== 'string' || !name) return { ok: false, why: 'no_name' };
  const man = doc.versions[version];
  if (!isObj(man) || man.name !== name || man.version !== version) {
    return { ok: false, name, version, why: 'manifest_mismatch' };
  }

  // The URL names the package too; it must be exactly /<name> (scoped: /@scope%2fname).
  let urlName;
  try { urlName = decodeURIComponent(String(urlPath || '').replace(/^\//, '')); } catch { return { ok: false, name, version, why: 'bad_url' }; }
  if (urlName !== name) return { ok: false, name, version, why: 'url_name_mismatch' };

  // The one attachment must be <basename>-<version>.tgz, the file the manifest points at.
  const base = name.includes('/') ? name.split('/')[1] : name;
  const want = `${base}-${version}.tgz`;
  if (atts[0] !== want) return { ok: false, name, version, why: 'attachment_name_mismatch' };
  const tarball = man.dist && typeof man.dist.tarball === 'string' ? man.dist.tarball : '';
  if (!tarball.endsWith(`/${want}`)) return { ok: false, name, version, why: 'dist_tarball_mismatch' };

  const data = doc._attachments[want] && doc._attachments[want].data;
  if (typeof data !== 'string' || !data) return { ok: false, name, version, why: 'no_tarball' };
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(data)) return { ok: false, name, version, why: 'bad_base64' };
  const tgz = Buffer.from(data, 'base64');
  const sha256 = crypto.createHash('sha256').update(tgz).digest('hex');

  // What installers will check must describe these same bytes.
  if (man.dist.shasum !== undefined &&
      man.dist.shasum !== crypto.createHash('sha1').update(tgz).digest('hex')) {
    return { ok: false, name, version, sha256, why: 'shasum_mismatch' };
  }
  if (man.dist.integrity !== undefined &&
      man.dist.integrity !== 'sha512-' + crypto.createHash('sha512').update(tgz).digest('base64')) {
    return { ok: false, name, version, sha256, why: 'integrity_mismatch' };
  }
  return { ok: true, name, version, sha256 };
}
