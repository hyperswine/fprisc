'use strict';
// project-description.js -- Read-only resolved project description consumer
// for the LSP (docs/2026-12-19-EXTBASE-AND-FPRPKG.md).
//
// Reads a fresh `.fpr/project-description.json` (published by `fpr describe --write`
// or a custom build script) or invokes `fpr describe --json` read-only.
// Never executes arbitrary build scripts on file open. Tracks manifest and
// lockfile inputs so toggling a feature or fixing a generator updates the
// editor immediately without a restart.
//
// A published file is data from the project folder, not from the toolchain,
// so it is believed only as far as it can be checked: it must describe this
// root, be newer than fpr.toml and fpr.lock whatever inputs it lists itself,
// and name the compiler in use. Of its flags only the ones that select what
// is checked (--system, --target, --host) reach the compiler's command line.

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');

const SCHEMA_VERSION = 1;
const cache = new Map();
const UNAVAILABLE = Symbol('describe unavailable');

function hashText(s) {
  return crypto.createHash('sha256').update(s).digest('hex');
}

function statSafe(p) {
  try { return fs.statSync(p); } catch (_) { return null; }
}

function readFileSafe(p) {
  try { return fs.readFileSync(p, 'utf8'); } catch (_) { return null; }
}

function validateDescription(data) {
  if (!data || typeof data !== 'object') return false;
  if (data.schemaVersion !== SCHEMA_VERSION) return false;
  if (!data.project || typeof data.project.root !== 'string') return false;
  if (!Array.isArray(data.roots) || !Array.isArray(data.flags)) return false;
  if (!data.toolchain || typeof data.toolchain.version !== 'string') return false;
  return true;
}

// The flags a description may put on the check command.
const CHECK_FLAG = /^--(system|target|host)=[A-Za-z0-9_.-]+$/;

function checkFlags(flags) {
  return (Array.isArray(flags) ? flags : []).filter(f => typeof f === 'string' && CHECK_FLAG.test(f));
}

function realSafe(p) {
  try { return fs.realpathSync(p); } catch (_) { return path.resolve(p); }
}

function isFresh(fileStat, inputs) {
  if (!fileStat) return false;
  for (const inp of inputs || []) {
    const st = statSafe(inp);
    if (st && st.mtimeMs > fileStat.mtimeMs) return false;
  }
  return true;
}

function loadPublishedFile(root) {
  const descPath = path.join(root, '.fpr', 'project-description.json');
  const st = statSafe(descPath);
  if (!st || !st.isFile()) return null;
  const raw = readFileSafe(descPath);
  if (!raw) return null;
  try {
    const data = JSON.parse(raw);
    if (!validateDescription(data)) {
      return {
        stale: true,
        descPath,
        data: null,
        warning: {
          code: 'invalid-project-description',
          severity: 'warning',
          message: `Unsupported or malformed ${path.relative(root, descPath)} (expected schemaVersion ${SCHEMA_VERSION}); falling back to direct resolution.`,
          file: descPath,
        },
      };
    }
    if (realSafe(data.project.root) !== realSafe(root)) {
      return {
        stale: true,
        descPath,
        data: null,
        warning: {
          code: 'invalid-project-description',
          severity: 'warning',
          message: `${path.relative(root, descPath)} describes another project (${data.project.root}); falling back to direct resolution.`,
          file: descPath,
        },
      };
    }
    // The manifest and the lock always count, whatever the file lists itself.
    const listed = (Array.isArray(data.inputs) ? data.inputs : []).filter(x => typeof x === 'string');
    const inputs = [...new Set([path.join(root, 'fpr.toml'), path.join(root, 'fpr.lock'), ...listed])];
    const fresh = isFresh(st, inputs);
    const dropped = data.flags.filter(f => !checkFlags([f]).length);
    const clean = { ...data, inputs, flags: checkFlags(data.flags),
      extraRoots: (Array.isArray(data.extraRoots) ? data.extraRoots : []).filter(r => typeof r === 'string' && path.isAbsolute(r)) };
    if (dropped.length) {
      clean.diagnostics = [...(Array.isArray(data.diagnostics) ? data.diagnostics : []), {
        code: 'project-description-flags',
        severity: 'warning',
        message: `${path.relative(root, descPath)} lists flags the editor does not pass to the compiler: ${dropped.map(String).join(' ')}`,
        file: descPath,
      }];
    }
    return { stale: !fresh, descPath, data: clean };
  } catch (_) {
    return {
      stale: true,
      descPath,
      data: null,
      warning: {
        code: 'invalid-project-description',
        severity: 'warning',
        message: `Could not parse ${path.relative(root, descPath)}; falling back to direct resolution.`,
        file: descPath,
      },
    };
  }
}

function resolveProjectDescription({ root, compiler, env }) {
  if (!root) return null;
  const manifestPath = path.join(root, 'fpr.toml');
  const descPath = path.join(root, '.fpr', 'project-description.json');
  const hasManifest = !!statSafe(manifestPath)?.isFile();
  const published = loadPublishedFile(root);

  if (!hasManifest && !published) return null;

  // If a published description exists, is fresh against the manifest, the lock
  // and its declared inputs, and was made by the compiler in use, use it
  // directly without spawning anything.
  const madeBy = published?.data?.toolchain?.compiler;
  const sameCompiler = !compiler || !path.isAbsolute(compiler) || !madeBy || realSafe(madeBy) === realSafe(compiler);
  if (published && published.data && !published.stale && sameCompiler) {
    const controls = [...new Set([descPath, ...(published.data.inputs || [])])];
    return { description: published.data, source: 'file', controls, stale: false };
  }

  // Otherwise, if fpr.toml is a real FP-RISC manifest and we have a compiler binary,
  // query `fpr describe --json` read-only (cached by manifest + lock + compiler state).
  if (hasManifest && compiler) {
    const manifestText = readFileSafe(manifestPath) || '';
    if (!/^\s*manifest\s*=/m.test(manifestText)) {
      if (published && published.data) {
        return { description: published.data, source: 'stale-file', controls: [manifestPath, descPath], stale: true };
      }
      return null;
    }
    const lockPath = path.join(root, 'fpr.lock');
    const lockText = readFileSafe(lockPath) || '';
    const descStat = statSafe(descPath);
    const compStat = path.isAbsolute(compiler) ? statSafe(compiler) : null;
    // Also include existence of any generated directories mentioned in fpr.toml
    // so creating/removing a generated dir invalidates the cache immediately.
    const genMatches = [...manifestText.matchAll(/generated\s*=\s*\[([^\]]*)\]/g)];
    const genDirs = genMatches.flatMap(m => [...m[1].matchAll(/"([^"]+)"/g)].map(x => {
      const abs = path.resolve(root, x[1]);
      return [abs, !!statSafe(abs)?.isDirectory()];
    }));
    const key = JSON.stringify([
      root,
      compiler,
      compStat ? [compStat.mtimeMs, compStat.size] : null,
      hashText(manifestText),
      hashText(lockText),
      descStat ? descStat.mtimeMs : null,
      genDirs,
      env?.FPR_HOME || '',
      env?.FPR_PATH || '',
    ]);
    // A compiler with no `describe` is remembered as such (UNAVAILABLE), and
    // every later call still reaches the published-file fallback below.
    const cached = cache.get(key);
    if (cached && cached !== UNAVAILABLE) return cached;

    const run = cached === UNAVAILABLE ? { error: new Error('unavailable') } : spawnSync(compiler, ['describe', '--json'], {
      cwd: root,
      env: env || process.env,
      encoding: 'utf8',
      timeout: 3000,
      maxBuffer: 256 * 1024,
    });
    if (!run.error && run.status === 0 && run.stdout) {
      try {
        const data = JSON.parse(run.stdout);
        if (validateDescription(data)) {
          const controls = [...new Set([manifestPath, descPath, ...(data.inputs || [])])];
          const res = { description: { ...data, flags: checkFlags(data.flags) }, source: 'cli', controls, stale: false };
          if (cache.size >= 64) cache.clear();
          cache.set(key, res);
          return res;
        }
      } catch (_) { /* fall through */ }
    }
    // If `fpr describe --json` failed (e.g. manifest parse error or older compiler):
    const errText = cached === UNAVAILABLE ? '' : (run.stderr || run.stdout || run.error?.message || '').trim();
    if (errText && /fpr describe:/.test(errText)) {
      const res = {
        description: null,
        source: 'error',
        controls: [manifestPath, descPath],
        stale: false,
        diagnostics: [{
          code: 'project-manifest',
          severity: 'error',
          message: errText.replace(/^fpr describe:\s*/, ''),
          file: manifestPath,
        }],
      };
      if (cache.size >= 64) cache.clear();
      cache.set(key, res);
      return res;
    }
    // Cache negative result when an older/mock compiler doesn't support `describe --json`
    if (cache.size >= 64) cache.clear();
    cache.set(key, UNAVAILABLE);
  }

  // Fallback: stale published description when compiler describe is unavailable.
  if (published && published.data) {
    const staleDiag = {
      code: 'stale-project-description',
      severity: 'warning',
      message: `${path.relative(root, descPath)} is out of date (older than fpr.toml or fpr.lock, or made by another compiler); re-run \`fpr describe --write\` or your build script to refresh.`,
      file: descPath,
    };
    return {
      description: {
        ...published.data,
        diagnostics: [...(published.data.diagnostics || []), staleDiag],
      },
      source: 'stale-file',
      controls: [...new Set([manifestPath, descPath, ...(published.data.inputs || [])])],
      stale: true,
    };
  }

  if (published && published.warning) {
    return {
      description: null,
      source: 'invalid-file',
      controls: [manifestPath, descPath],
      stale: true,
      diagnostics: [published.warning],
    };
  }

  return null;
}

function clear() {
  cache.clear();
}

module.exports = {
  SCHEMA_VERSION,
  resolveProjectDescription,
  validateDescription,
  clear,
};
