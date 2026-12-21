'use strict';
// End-to-end verification of the shared CLI + LSP resolved project description
// (docs/2026-12-19-EXTBASE-AND-FPRPKG.md):
//   1. Machine-readable schemaVersion 1 + profile identity + roots/aliases/flags
//   2. Toggling a feature that adds an import: CLI (`fpr check`) and LSP agree
//      before and after the edit without an editor restart
//   3. Unsupported toolchain/SDK produces an actionable diagnostic
//   4. Missing generated directory produces an actionable diagnostic and clears
//      once created without an editor restart
//   5. Published `.fpr/project-description.json` is consumed read-only and
//      staleness is detected when `fpr.toml` moves ahead

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { createChecker, compilerContext } = require('../server/compiler-check');
const projectDescription = require('../server/project-description');

const repoRoot = path.resolve(__dirname, '../..');
const fprBin = path.join(repoRoot, 'fpr');

function writeFile(p, text) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, text, 'utf8');
}

function runFpr(cwd, args) {
  return spawnSync(fprBin, args, {
    cwd,
    env: { ...process.env, FPR_HOME: repoRoot },
    encoding: 'utf8',
    timeout: 30000,
  });
}

function waitCheck(checker, file) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`timed out checking ${file}`)), 30000);
    checker._onNext = (f, res) => {
      if (f === file && res !== null) {
        clearTimeout(timer);
        checker._onNext = null;
        resolve(res);
      }
    };
    checker.check(file);
  });
}

async function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-proj-desc-'));
  try {
    const manifestPath = path.join(tmp, 'fpr.toml');
    const mainFpr = path.join(tmp, 'src', 'main.fpr');
    const previewMod = path.join(tmp, 'features', 'preview', 'preview_mod.fpr');

    // Determine running compiler version from `fpr --version` or toolchain fallback
    const verRun = runFpr(tmp, ['--version']);
    assert.strictEqual(verRun.status, 0, verRun.stderr);
    const verMatch = /(\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?)/.exec(verRun.stdout + verRun.stderr);
    const runningVersion = verMatch ? verMatch[1] : '0.23.0';

    const makeManifest = ({ preview, toolchain = runningVersion, generated = [] }) => [
      'manifest = 1',
      '',
      '[project]',
      'name = "demo"',
      'version = "0.1.0"',
      'kind = "cli"',
      'entry = "src/main.fpr"',
      'profile = "extbase"',
      '',
      '[toolchain]',
      `fpr = "${toolchain}"`,
      '',
      '[features]',
      `preview = ${preview ? 'true' : 'false'}`,
      '',
      '[feature_roots]',
      'preview = ["features/preview"]',
      '',
      ...(generated.length ? ['[paths]', `generated = [${generated.map(g => `"${g}"`).join(', ')}]`, ''] : []),
      '[aliases]',
      'ui = "std/ui"',
      '',
      '[providers]',
      'ui = "std/ui"',
      '',
      '[metadata]',
      'team = "desktop"',
      '',
    ].join('\n');

    writeFile(previewMod, 'banner = "preview-ready".\n');
    writeFile(mainFpr, 'Preview = use "preview_mod".\nmain = print Preview.banner.\n');
    writeFile(manifestPath, makeManifest({ preview: false }));

    // 1. Check `fpr describe --json` schema and profile identity
    const desc0 = runFpr(tmp, ['describe', '--json']);
    assert.strictEqual(desc0.status, 0, desc0.stderr);
    const parsed0 = JSON.parse(desc0.stdout);
    assert.strictEqual(parsed0.schemaVersion, 1);
    assert.strictEqual(parsed0.project.name, 'demo');
    assert.strictEqual(parsed0.profile.language, 'extbase');
    assert.ok(parsed0.profile.identity.startsWith('fpr-profile:v1:extbase'));
    assert.strictEqual(parsed0.features.preview, false);
    assert.strictEqual(parsed0.aliases.ui, 'std/ui');
    assert.strictEqual(parsed0.providers.ui, 'std/ui');
    assert.strictEqual(parsed0.toolchain.compatible, true);
    assert.strictEqual(parsed0.extraRoots.length, 0);

    // 2. Toggle feature that adds an import: CLI and LSP must agree before & after
    const cliBefore = runFpr(tmp, ['check', '--fresh']);
    assert.notStrictEqual(cliBefore.status, 0, 'CLI check should fail when preview = false');

    const checker = createChecker({
      settings: () => ({ home: repoRoot, compilerPath: fprBin }),
      workspaceRoot: () => tmp,
      readText: f => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8') : null),
      onResult: (f, res) => { if (checker._onNext) checker._onNext(f, res); },
      onMissing: (c, e) => { throw new Error(`missing compiler ${c}: ${e}`); },
      delay: 10,
    });

    const lspBefore = await waitCheck(checker, mainFpr);
    const beforeDiags = lspBefore.get(mainFpr) || [];
    assert.ok(beforeDiags.some(d => /preview_mod/.test(d.message)), `LSP should report missing preview_mod, got: ${JSON.stringify(beforeDiags)}`);

    // Now flip preview = true in fpr.toml (no editor restart!)
    writeFile(manifestPath, makeManifest({ preview: true }));
    const cliAfter = runFpr(tmp, ['check', '--fresh']);
    assert.strictEqual(cliAfter.status, 0, `CLI check should pass when preview = true: ${cliAfter.stdout}${cliAfter.stderr}`);

    const lspAfter = await waitCheck(checker, mainFpr);
    const afterDiags = lspAfter.get(mainFpr) || [];
    assert.strictEqual(afterDiags.length, 0, `LSP should pass after enabling preview, got: ${JSON.stringify(afterDiags)}`);

    // 3. Missing generator produces actionable diagnostic and clears once created
    writeFile(manifestPath, makeManifest({ preview: true, generated: ['build/gen'] }));
    const lspMissingGen = await waitCheck(checker, mainFpr);
    const genDiags = lspMissingGen.get(manifestPath) || [];
    assert.ok(genDiags.some(d => d.code === 'missing-generator'), `Expected missing-generator diagnostic, got: ${JSON.stringify(genDiags)}`);

    fs.mkdirSync(path.join(tmp, 'build', 'gen'), { recursive: true });
    const lspWithGen = await waitCheck(checker, mainFpr);
    const genDiagsAfter = lspWithGen.get(manifestPath) || [];
    assert.ok(!genDiagsAfter.some(d => d.code === 'missing-generator'), `Expected missing-generator to clear, got: ${JSON.stringify(genDiagsAfter)}`);

    // 4. Unsupported toolchain/SDK produces actionable diagnostic while keeping basic editing available
    writeFile(manifestPath, makeManifest({ preview: true, toolchain: '9.9.0' }));
    const lspBadSdk = await waitCheck(checker, mainFpr);
    const sdkDiags = lspBadSdk.get(manifestPath) || [];
    assert.ok(sdkDiags.some(d => d.code === 'unsupported-toolchain' && d.severity === 1), `Expected unsupported-toolchain diagnostic, got: ${JSON.stringify(sdkDiags)}`);

    // 5. Published `.fpr/project-description.json` read-only consumption & staleness detection
    writeFile(manifestPath, makeManifest({ preview: true }));
    const writeRun = runFpr(tmp, ['describe', '--write']);
    assert.strictEqual(writeRun.status, 0, writeRun.stderr);
    const publishedPath = path.join(tmp, '.fpr', 'project-description.json');
    assert.ok(fs.existsSync(publishedPath), 'expected .fpr/project-description.json to be written');

    projectDescription.clear();
    const freshRes = projectDescription.resolveProjectDescription({ root: tmp, compiler: null, env: {} });
    assert.strictEqual(freshRes.source, 'file');
    assert.strictEqual(freshRes.stale, false);
    assert.strictEqual(freshRes.description.features.preview, true);

    // Touch fpr.toml into the future to simulate a stale published file with no compiler
    const future = new Date(Date.now() + 5000);
    fs.utimesSync(manifestPath, future, future);
    const staleRes = projectDescription.resolveProjectDescription({ root: tmp, compiler: null, env: {} });
    assert.strictEqual(staleRes.source, 'stale-file');
    assert.strictEqual(staleRes.stale, true);
    assert.ok(staleRes.description.diagnostics.some(d => d.code === 'stale-project-description'));

    // 6. A published file is believed only as far as it can be checked.
    // 6a. The stale-file fallback is still there on later calls with a
    //     compiler that has no `describe` (it used to work once, then return null).
    const oldCompiler = path.join(tmp, 'old-fpr');
    writeFile(oldCompiler, '#!/bin/sh\nexit 1\n');
    fs.chmodSync(oldCompiler, 0o755);
    projectDescription.clear();
    for (const attempt of [1, 2, 3]) {
      const again = projectDescription.resolveProjectDescription({ root: tmp, compiler: oldCompiler, env: {} });
      assert.ok(again, `fallback lost on call ${attempt}`);
      assert.strictEqual(again.source, 'stale-file', `call ${attempt}`);
      assert.ok(again.description.diagnostics.some(d => d.code === 'stale-project-description'));
    }
    // 6b. A file that lists no inputs is still stale once fpr.toml is newer.
    const publishedData = JSON.parse(fs.readFileSync(publishedPath, 'utf8'));
    writeFile(publishedPath, JSON.stringify({ ...publishedData, inputs: [] }));
    const past = new Date(Date.now() - 60000);
    fs.utimesSync(publishedPath, past, past);
    const noInputs = projectDescription.resolveProjectDescription({ root: tmp, compiler: null, env: {} });
    assert.strictEqual(noInputs.source, 'stale-file');
    // 6c. Only flags that select what is checked reach the command line, and
    //     a description made by another compiler is not used as fresh.
    const later = new Date(Date.now() + 60000);
    writeFile(publishedPath, JSON.stringify({ ...publishedData, flags: ['--system=posix', '--evil-flag', '-o', '/tmp/x'] }));
    fs.utimesSync(publishedPath, later, later);
    const filtered = projectDescription.resolveProjectDescription({ root: tmp, compiler: null, env: {} });
    assert.strictEqual(filtered.source, 'file');
    assert.deepStrictEqual(filtered.description.flags, ['--system=posix']);
    assert.ok(filtered.description.diagnostics.some(d => d.code === 'project-description-flags'));
    projectDescription.clear();
    const otherCompiler = projectDescription.resolveProjectDescription({ root: tmp, compiler: oldCompiler, env: {} });
    assert.strictEqual(otherCompiler.source, 'stale-file', 'a description made by another compiler is not fresh');
    // 6d. A file that describes another project is not used at all.
    writeFile(publishedPath, JSON.stringify({ ...publishedData, project: { ...publishedData.project, root: path.join(os.tmpdir(), 'somewhere-else') } }));
    fs.utimesSync(publishedPath, later, later);
    const foreign = projectDescription.resolveProjectDescription({ root: tmp, compiler: null, env: {} });
    assert.strictEqual(foreign.source, 'invalid-file');
    assert.ok(foreign.diagnostics.some(d => d.code === 'invalid-project-description'));
    fs.rmSync(publishedPath);
    projectDescription.clear();

    // 7. [aliases] resolve the same way in `fpr check` and in the editor.
    writeFile(path.join(tmp, 'vendor', 'ui.fpr'), 'title = "vendor-ui".\n');
    writeFile(manifestPath, makeManifest({ preview: true }).replace('ui = "std/ui"\n\n[providers]', 'ui = "vendor/ui"\nlist = "std/list"\n\n[providers]'));
    writeFile(mainFpr, 'Ui = use "ui".\nL = use "list".\nmain = print "{Ui.title} {L.sum [1, 2]}".\n');
    const aliasCli = runFpr(tmp, ['check']);
    assert.strictEqual(aliasCli.status, 0, aliasCli.stdout + aliasCli.stderr);
    const aliasLsp = await waitCheck(checker, mainFpr);
    assert.strictEqual((aliasLsp.get(mainFpr) || []).filter(d => d.severity === 1).length, 0, JSON.stringify(aliasLsp.get(mainFpr)));
    const aliasCtx = compilerContext(mainFpr, { home: repoRoot, compilerPath: fprBin }, tmp);
    assert.ok(/(^|[:;])ui=.*vendor[\\/]ui/.test(aliasCtx.env.FPR_ALIASES || ''), `FPR_ALIASES: ${aliasCtx.env.FPR_ALIASES}`);
    writeFile(previewMod, 'banner = "preview-ready".\n');
    writeFile(mainFpr, 'Preview = use "preview_mod".\nmain = print Preview.banner.\n');

    // Also verify compilerContext exposes the resolved project description and extraRoots
    const ctx = compilerContext(mainFpr, { home: repoRoot, compilerPath: fprBin }, tmp);
    assert.ok(ctx.project && ctx.project.schemaVersion === 1);
    assert.ok(ctx.modulePaths.some(p => p.endsWith(path.join('features', 'preview'))));

    await checker.dispose();
    console.log('project-description: ok (CLI + LSP agreement, feature toggle, missing generator, unsupported toolchain, published file staleness and trust, aliases)');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

main().catch(err => {
  console.error(err);
  process.exit(1);
});
