'use strict';
// Mirror Home.inPackages. fpr pkg materialises the selected entry in
// .fpr-entry. The lockfile describes installation, not module lookup.
const fs = require('fs');
const path = require('path');
const reserved = new Set(['std', 'core', 'sol', 'runtime', 'machine']);

function packageCandidates(from, name, extensions, track = () => {}) {
  const [pkg, ...rest] = name.split('/');
  if (!pkg || reserved.has(pkg) || path.isAbsolute(name) || name.includes('\\') ||
      name.split('/').some(p => !p || p === '.' || p === '..')) return [];
  let dir = path.dirname(from);
  try { dir = fs.realpathSync(dir); } catch (_) { /* new editor buffer */ }
  for (;;) {
    const deps = path.join(dir, '.fpr', 'deps');
    const root = path.join(deps, pkg);
    let entry = rest.join('/');
    if (!entry) {
      const marker = path.join(root, '.fpr-entry');
      track(marker);
      try { entry = fs.readFileSync(marker, 'utf8').trim(); }
      catch (e) { if (e.code !== 'ENOENT') return []; entry = pkg; }
    }
    // A project-controlled marker must stay within the package.
    const file = path.resolve(root, entry);
    const rel = path.relative(root, file);
    if (!rel || path.isAbsolute(entry) || path.isAbsolute(rel) || rel === '..' || rel.startsWith('..' + path.sep)) return [];
    const candidates = extensions.includes(path.extname(file)) ? [file] : extensions.map(ext => file + ext);
    // Track missing nearer candidates too, so a later install invalidates
    // snapshots that used an ancestor package or FPR_PATH.
    let installed = false;
    try { installed = fs.statSync(deps).isDirectory(); } catch (_) { /* ascend */ }
    if (installed) return candidates;
    for (const candidate of candidates) track(candidate);
    const parent = path.dirname(dir);
    if (parent === dir) return [];
    dir = parent;
  }
}
module.exports = { packageCandidates };
