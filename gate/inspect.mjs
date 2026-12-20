// Pure check of one npm publish body (no I/O), so it can be unit-tested.
// Returns {ok:true, name, version, sha256} or {ok:false, why, ...what was read}.
import crypto from 'node:crypto';
import zlib from 'node:zlib';

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

// What installers act on. The manifest in the PUT body must say exactly what the package's own package.json says
// for each of these, so approved bytes can't ship under different install metadata.
const INSTALL_FIELDS = ['name', 'version', 'main', 'bin', 'scripts', 'dependencies', 'optionalDependencies',
  'peerDependencies', 'peerDependenciesMeta', 'bundleDependencies', 'bundledDependencies', 'os', 'cpu', 'engines',
  'exports', 'type', 'directories'];
const MAX_UNPACKED = 64 * 1024 * 1024;

// Canonical JSON: object keys sorted, so key order never decides a match.
function canon(v) {
  if (Array.isArray(v)) return '[' + v.map(canon).join(',') + ']';
  if (isObj(v)) return '{' + Object.keys(v).sort().map((k) => JSON.stringify(k) + ':' + canon(v[k])).join(',') + '}';
  return JSON.stringify(v === undefined ? null : v);
}
// npm turns a string "bin" into {<package basename>: path} and drops a leading "./".
function normBin(bin, name) {
  if (bin === undefined) return undefined;
  const o = typeof bin === 'string' ? { [String(name).split('/').pop()]: bin } : bin;
  if (!isObj(o)) return o;
  return Object.fromEntries(Object.entries(o).map(([k, v]) => [k, typeof v === 'string' ? v.replace(/^\.\//, '') : v]));
}

// package/package.json from a .tgz (gzip + ustar), after checking every entry. Returns {json, gyp} or {why}.
// Two entries named package/package.json = refused.
export function packageJsonFromTgz(tgz) {
  let tar;
  try { tar = zlib.gunzipSync(tgz, { maxOutputLength: MAX_UNPACKED }); } catch { return { why: 'tarball_not_gzip' }; }
  let found = null, count = 0, off = 0, gyp = false;
  const str = (b, a, n) => { const s = b.subarray(a, a + n); const z = s.indexOf(0); return s.subarray(0, z < 0 ? n : z).toString('utf8'); };
  while (off + 512 <= tar.length) {
    const h = tar.subarray(off, off + 512);
    if (h.every((x) => x === 0)) {
      // End of archive. Everything after it must be zero too: npm's tar reader keeps reading past a lone zero
      // block (GNU tar and this walker stop), so data there would install unseen by the bake and the Reviewer.
      if (!tar.subarray(off).every((x) => x === 0)) return { why: 'tarball_data_after_end' };
      break;
    }
    const size = parseInt(str(h, 124, 12).trim() || '0', 8);
    if (!Number.isFinite(size) || size < 0) return { why: 'tarball_bad_header' };
    const type = String.fromCharCode(h[156] || 48);
    let name = str(h, 0, 100);
    if (str(h, 257, 6).startsWith('ustar')) { const pre = str(h, 345, 155); if (pre) name = pre + '/' + name; }
    name = name.replace(/^\.\//, '');
    // pax (x, g) and GNU long-name (L, K) headers can rename the next entry for tar/npm but not for this reader:
    // refuse them outright (npm pack of a normal package emits none).
    if ('xgLK'.includes(type)) return { why: 'tarball_extended_header' };
    // Every entry is a plain file or folder under package/: npm strips the first path part whatever it is, so an
    // entry under any other top folder would install unseen beside what the bake tested and the Reviewer read; a
    // link or device would let unpacking write outside its folder (on the host, at bake time).
    if (type !== '0' && type !== '\0' && type !== '5') return { why: 'tarball_entry_not_plain', entry: name };
    if (!name.startsWith('package/')) return { why: 'tarball_entry_outside_package', entry: name };
    if (name.split('/').some((part) => part === '..' || part === '.')) return { why: 'tarball_entry_dot_path', entry: name };
    if (name === 'package/binding.gyp') gyp = true;
    if (name === 'package/package.json') {
      if (type !== '0' && type !== '\0') return { why: 'tarball_package_json_not_file' };
      count++; found = tar.subarray(off + 512, off + 512 + size);
    }
    off += 512 + Math.ceil(size / 512) * 512;
  }
  // The loop also ends with less than one block left: those bytes must be zero as well.
  if (off < tar.length && !tar.subarray(off).every((x) => x === 0)) return { why: 'tarball_data_after_end' };
  if (count === 0) return { why: 'tarball_no_package_json' };
  if (count > 1) return { why: 'tarball_package_json_twice' };
  try { const j = JSON.parse(found.toString('utf8')); return isObj(j) ? { json: j, gyp } : { why: 'tarball_package_json_not_object' }; }
  catch { return { why: 'tarball_package_json_not_json' }; }
}

// Code that npm runs on the machine of whoever installs the package: lifecycle scripts, or a binding.gyp (npm runs
// node-gyp rebuild for it when there is no install script). A worm's usual way in. Returns the list, empty = none.
const INSTALL_SCRIPTS = ['preinstall', 'install', 'postinstall', 'prepare'];
export function installTimeCode(pj) {
  const scripts = isObj(pj.json?.scripts) ? pj.json.scripts : {};
  const found = INSTALL_SCRIPTS.filter((k) => scripts[k] !== undefined);
  if (pj.gyp || pj.json?.gypfile === true) found.push('binding.gyp');
  return found;
}

// An approval counts for a limited time only (default 30 minutes): an old approval lying around is not a key.
export const APPROVAL_TTL_MS = 30 * 60 * 1000;
export function approvalFresh(row, now = Date.now(), ttl = APPROVAL_TTL_MS) {
  const at = Date.parse(row?.at ?? '');
  return Number.isFinite(at) && at <= now + 5000 && now - at <= ttl;
}

// What a publish body may hold, as npm 11 sends it (measured): anything else a registry might act on is refused.
// 'deprecated' is never allowed: Verdaccio reads such a PUT as a package change, which drops other versions and
// replaces the dist-tags.
const TOP_KEYS = new Set(['_id', 'name', 'description', 'dist-tags', 'versions', '_attachments', 'access', 'readme']);
const NPM_ADDED = new Set(['_id', '_nodeVersion', '_npmVersion', '_npmUser', 'dist', 'readme', 'readmeFilename',
  'gitHead', '_hasShrinkwrap', '_integrity', '_resolved', '_from']);

// The request head of a publish: one JSON content type, UTF-8 or no charset, no content encoding. The gate reads the
// body as UTF-8; a registry told another charset (utf-7, utf-16) could read different JSON from the same bytes.
export function checkPublishHeaders(headers) {
  const all = (n) => (headers || []).filter((h) => String(h.name).toLowerCase() === n).map((h) => String(h.value));
  const ct = all('content-type');
  if (ct.length !== 1) return `content_type_${ct.length}`;
  const [type, ...params] = ct[0].split(';').map((x) => x.trim().toLowerCase());
  if (type !== 'application/json') return 'content_type_not_json';
  for (const p of params) {
    if (!p) continue;
    const [k, v] = p.split('=').map((x) => x.trim().replace(/^"|"$/g, ''));
    if (k !== 'charset' || (v !== 'utf-8' && v !== 'utf8')) return 'content_type_param';
  }
  if (all('content-encoding').length || all('transfer-encoding').some((v) => !/^chunked$/i.test(v.trim()))) return 'content_encoding';
  return null;
}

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
  const extraTop = Object.keys(doc).find((k) => !TOP_KEYS.has(k));
  if (extraTop !== undefined) return { ok: false, name, version, why: 'body_unknown_key', key: extraTop };
  if (doc._id !== undefined && doc._id !== name) return { ok: false, name, version, why: 'body_id_mismatch' };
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
  // dist-tags: exactly one tag, pointing at this version (no moving another tag in the same PUT).
  const tags = doc['dist-tags'];
  if (!isObj(tags) || Object.keys(tags).length !== 1 || Object.values(tags)[0] !== version) {
    return { ok: false, name, version, sha256, why: 'dist_tags_not_this_version' };
  }
  // The install metadata must be the package's own.
  const pj = packageJsonFromTgz(tgz);
  if (pj.why) return { ok: false, name, version, sha256, why: pj.why };
  for (const f of INSTALL_FIELDS) {
    const a = f === 'bin' ? normBin(man[f], name) : man[f];
    const b = f === 'bin' ? normBin(pj.json[f], name) : pj.json[f];
    if (canon(a) !== canon(b)) return { ok: false, name, version, sha256, why: `manifest_differs_${f}` };
  }
  // Every key of the version manifest is the package's own (package.json) or one npm adds; never 'deprecated'.
  for (const k of Object.keys(man)) {
    if (k === 'deprecated') return { ok: false, name, version, sha256, why: 'manifest_deprecated' };
    if (!NPM_ADDED.has(k) && !Object.prototype.hasOwnProperty.call(pj.json, k)) {
      return { ok: false, name, version, sha256, why: 'manifest_unknown_key', key: k };
    }
  }
  if (pj.json.deprecated !== undefined) return { ok: false, name, version, sha256, why: 'manifest_deprecated' };
  if (man._id !== undefined && man._id !== `${name}@${version}`) return { ok: false, name, version, sha256, why: 'manifest_id_mismatch' };
  // Nothing in it runs on install.
  const code = installTimeCode(pj);
  if (code.length) return { ok: false, name, version, sha256, why: 'install_scripts', install: code };
  return { ok: true, name, version, sha256 };
}
