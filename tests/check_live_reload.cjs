#!/usr/bin/env node
// Intent: the live reload path end to end, as a browser meets it: `fpr watch`
// with `Live.withReload` over real loopback HTTP and WebSocket connections.
// tests/sol-checks/live-reload.sol runs this where Node has a WebSocket client.
// CI's container has no Node: tests/sol-checks/publish-reload.sol covers there
// what needs no browser. Groups:
//   1. project mode: v1 -> v2 -> refused syntax -> refused signature -> v3
//   2. explicit --module name=path
//   3. a failed module group rolls back and can be retried
//   4. what an editor does to a running watch: an undo, a second save while the
//      first is being published, and a stop in the middle of a publication
'use strict';

const assert = require('node:assert/strict');
const { spawn, execFileSync } = require('node:child_process');
const http = require('node:http');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const REPO = path.resolve(__dirname, '..');
const FPR = process.env.FPR_BIN || path.join(REPO, 'fpr');

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function httpGet(port, reqPath = '/') {
  return new Promise((resolve, reject) => {
    const req = http.get({ host: '127.0.0.1', port, path: reqPath }, (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
    });
    req.on('error', reject);
  });
}

function renderText(s, d) {
  let out = '';
  for (let i = 0; i < s.length; i++) {
    out += s[i];
    if (i < d.length && d[i] !== '\x1d') out += d[i];
  }
  return out;
}

function applyFrameToArrays(cur, msg) {
  if (msg.p === 3) {
    for (const [at, del, ins] of msg.s || []) cur.s.splice(at, del, ...ins);
    for (const [at, del, ins] of msg.d || []) cur.d.splice(at, del, ...ins);
    return true;
  }
  if (msg.p === 2) {
    if (msg.s) cur.s.splice(msg.s[0], msg.s[1], ...msg.s[2]);
    if (msg.d) cur.d.splice(msg.d[0], msg.d[1], ...msg.d[2]);
    return true;
  }
  if (Array.isArray(msg.s)) {
    cur.s = msg.s.slice();
    cur.d = (msg.d || []).slice();
    return true;
  }
  if (msg.d && typeof msg.d === 'object' && !Array.isArray(msg.d)) {
    for (const [k, v] of Object.entries(msg.d)) cur.d[Number(k)] = v;
    return true;
  }
  return false;
}

function openWs(port) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?lv=3`);
    const queue = [];
    const waiters = [];
    const cur = { s: [], d: [] };
    let closed = false;

    ws.addEventListener('message', (ev) => {
      const parsed = JSON.parse(ev.data);
      const isRender = applyFrameToArrays(cur, parsed);
      const entry = { msg: parsed, isRender, html: isRender ? renderText(cur.s, cur.d) : null };
      if (waiters.length > 0) waiters.shift()(entry);
      else queue.push(entry);
    });
    ws.addEventListener('close', () => {
      closed = true;
      while (waiters.length > 0) waiters.shift()(null);
    });
    ws.addEventListener('open', () => {
      resolve({
        ws,
        get isClosed() { return closed; },
        send(obj) { ws.send(JSON.stringify(obj)); },
        next(timeoutMs = 15000) {
          if (queue.length > 0) return Promise.resolve(queue.shift());
          if (closed) return Promise.resolve(null);
          return new Promise((res, rej) => {
            const t = setTimeout(() => rej(new Error(`WS next() timed out after ${timeoutMs}ms`)), timeoutMs);
            waiters.push((item) => { clearTimeout(t); res(item); });
          });
        },
        async waitFor(pred, timeoutMs = 15000) {
          const deadline = Date.now() + timeoutMs;
          while (Date.now() < deadline) {
            const rem = Math.max(20, deadline - Date.now());
            const item = await this.next(rem);
            if (!item) throw new Error('WebSocket closed unexpectedly before predicate matched');
            if (pred(item)) return item;
          }
          throw new Error('waitFor timed out');
        },
        close() { try { ws.close(); } catch (_) {} },
      });
    });
    ws.addEventListener('error', (e) => reject(e));
  });
}

function startWatch(cwd, args, env = {}) {
  return new Promise((resolve, reject) => {
    const proc = spawn(FPR, ['watch', ...args], {
      cwd,
      env: { ...process.env, FPR_HOME: REPO, ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    let err = '';
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        proc.kill('SIGKILL');
        reject(new Error(`fpr watch timed out starting.\nstdout:\n${out}\nstderr:\n${err}`));
      }
    }, 60000);
    proc.stdout.setEncoding('utf8');
    proc.stderr.setEncoding('utf8');
    proc.stdout.on('data', (chunk) => {
      out += chunk;
      const m = out.match(/ready (\d+)/);
      if (m && !settled) {
        settled = true;
        clearTimeout(timer);
        resolve({
          port: Number(m[1]),
          proc,
          get stdout() { return out; },
          get stderr() { return err; },
          async waitStderr(substr, timeoutMs = 15000) {
            const deadline = Date.now() + timeoutMs;
            while (Date.now() < deadline) {
              if (err.includes(substr)) return;
              await sleep(50);
            }
            throw new Error(`Timed out waiting for stderr containing ${JSON.stringify(substr)}.\nstderr:\n${err}`);
          },
          stop() {
            return new Promise((done) => {
              if (proc.exitCode !== null) return done();
              proc.once('exit', () => done());
              proc.kill('SIGTERM');
              setTimeout(() => {
                if (proc.exitCode === null) proc.kill('SIGKILL');
              }, 2000);
            });
          },
        });
      }
    });
    proc.stderr.on('data', (chunk) => (err += chunk));
    proc.once('exit', (code) => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        reject(new Error(`fpr watch exited early (${code}).\nstdout:\n${out}\nstderr:\n${err}`));
      }
    });
  });
}

function writeAtomic(filePath, content) {
  const tmp = `${filePath}.tmp`;
  fs.writeFileSync(tmp, content, 'utf8');
  fs.renameSync(tmp, filePath);
}

// A project whose fpr.toml names `view` as its one reloadable module.
function reloadProject(proj, appSource, firstView) {
  fs.mkdirSync(path.join(proj, 'src'), { recursive: true });
  fs.writeFileSync(
    path.join(proj, 'fpr.toml'),
    ['manifest = 1', '', '[project]', 'name = "reloaddemo"', 'version = "0.1.0"', 'kind = "service"',
      'entry = "src/main.fpr"', '', '[toolchain]', 'fpr = "0.25.0-dev"', '', '[reload]', 'modules = ["view"]', ''].join('\n'),
    'utf8'
  );
  fs.writeFileSync(path.join(proj, 'src/main.fpr'), appSource, 'utf8');
  fs.writeFileSync(path.join(proj, 'src/view.fpr'), firstView, 'utf8');
}

async function until(pred, timeoutMs, what) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (pred()) return;
    await sleep(10);
  }
  throw new Error(`Timed out waiting for ${what}`);
}

async function runTests() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-livereload-'));
  let passed = 0;
  async function test(name, fn) {
    process.stdout.write(`  - ${name} ... `);
    await fn();
    passed++;
    console.log('ok');
  }

  const appSource = fs.readFileSync(path.join(REPO, 'tests/livereload_web.fpr'), 'utf8');

  try {
    // =========================================================================
    // 1. Project mode (`fpr watch -- --port=0` reading fpr.toml [reload]):
    //    v1 -> WS state mutation -> compatible v2 -> syntax/type error refused ->
    //    incompatible signature refused -> compatible v3 recovery
    // =========================================================================
    await test('1. Project-mode fpr watch + Live.withReload full lifecycle (v1 -> v2 -> bad syntax -> ABI break -> v3)', async () => {
      const proj = path.join(tmpDir, 'proj1');
      fs.mkdirSync(path.join(proj, 'src'), { recursive: true });
      fs.writeFileSync(
        path.join(proj, 'fpr.toml'),
        [
          'manifest = 1',
          '',
          '[project]',
          'name = "reloaddemo"',
          'version = "0.1.0"',
          'kind = "service"',
          'entry = "src/main.fpr"',
          '',
          '[toolchain]',
          'fpr = "0.25.0-dev"',
          '',
          '[reload]',
          'modules = ["view"]',
          '',
        ].join('\n'),
        'utf8'
      );
      fs.writeFileSync(path.join(proj, 'src/main.fpr'), appSource, 'utf8');
      fs.writeFileSync(
        path.join(proj, 'src/view.fpr'),
        'profile base.\nrenderLabel : Int -> String .\nrenderLabel n = "v1:count={n}".\n',
        'utf8'
      );

      // Confirm `fpr check` accepts `[reload]` in fpr.toml
      execFileSync(FPR, ['check'], { cwd: proj, env: { ...process.env, FPR_HOME: REPO }, stdio: 'pipe' });

      const srv = await startWatch(proj, ['--', '--port=0'], {
        LIVE_RELOAD_STORE: path.join(proj, 'state.kvlog'),
      });
      try {
        // Initial HTTP render shows v1
        const res = await httpGet(srv.port, '/');
        assert.equal(res.status, 200);
        assert(res.body.includes('v1:count=0'), `Expected v1:count=0 in HTTP body, got:\n${res.body}`);

        // Open WebSocket and mutate state to count=2
        const ws = await openWs(srv.port);
        try {
          const f0 = await ws.waitFor((f) => f.isRender && f.html.includes('v1:count=0'));
          assert(f0.html.includes('v1:count=0'));

          ws.send({ msg: '=["Inc"]', arg: '' });
          await ws.waitFor((f) => f.isRender && f.html.includes('v1:count=1'));
          ws.send({ msg: '=["Inc"]', arg: '' });
          await ws.waitFor((f) => f.isRender && f.html.includes('v1:count=2'));

          // Compatible v2 reload: WS stays open, count stays 2, label switches to v2, notice appears
          writeAtomic(
            path.join(proj, 'src/view.fpr'),
            'profile base.\nrenderLabel : Int -> String .\nrenderLabel n = "v2:count={n}".\n'
          );
          const fV2 = await ws.waitFor((f) => f.isRender && f.html.includes('v2:count=2'), 20000);
          assert(!ws.isClosed, 'WebSocket must stay open across compatible reload');
          assert(fV2.html.includes('Live Reload new view#'), `Expected reload notice in v2 frame, got: ${fV2.html}`);

          // Syntax/type error: refused by fpr watch, app stays alive on v2, WS still responds
          writeAtomic(
            path.join(proj, 'src/view.fpr'),
            'profile base.\nrenderLabel : Int -> String .\nrenderLabel n = 1 + "broken".\n'
          );
          await srv.waitStderr('publication refused for view');
          ws.send({ msg: '=["Inc"]', arg: '' });
          const fAfterErr = await ws.waitFor((f) => f.isRender && f.html.includes('v2:count=3'));
          assert(fAfterErr.html.includes('v2:count=3'), 'App must keep serving v2 after syntax/type refusal');
          assert(!ws.isClosed, 'WebSocket must stay open after refused edit');

          // Incompatible signature change (without --major): refused by fpr commit, app stays on v2
          const errLenBeforeAbi = srv.stderr.length;
          writeAtomic(
            path.join(proj, 'src/view.fpr'),
            'profile base.\nrenderLabel : String -> String .\nrenderLabel s = "broken-abi:{s}".\n'
          );
          const abiDeadline = Date.now() + 15000;
          while (Date.now() < abiDeadline && !srv.stderr.slice(errLenBeforeAbi).includes('publication refused for view')) {
            await sleep(50);
          }
          assert(
            srv.stderr.slice(errLenBeforeAbi).includes('publication refused for view'),
            `Expected ABI break refusal in stderr:\n${srv.stderr.slice(errLenBeforeAbi)}`
          );
          ws.send({ msg: '=["Inc"]', arg: '' });
          const fAfterAbi = await ws.waitFor((f) => f.isRender && f.html.includes('v2:count=4'));
          assert(fAfterAbi.html.includes('v2:count=4'), 'App must keep serving v2 after incompatible signature refusal');
          assert(!ws.isClosed, 'WebSocket must stay open after ABI refusal');

          // Compatible v3 recovery: adopted in-process on same WS, count stays 4
          writeAtomic(
            path.join(proj, 'src/view.fpr'),
            'profile base.\nrenderLabel : Int -> String .\nrenderLabel n = "v3:count={n}".\n'
          );
          const fV3 = await ws.waitFor((f) => f.isRender && f.html.includes('v3:count=4'), 20000);
          assert(fV3.html.includes('v3:count=4'));
          assert(!ws.isClosed, 'WebSocket must stay open across v3 recovery');
        } finally {
          ws.close();
        }
      } finally {
        await srv.stop();
      }
    });

    // =========================================================================
    // 2. Explicit CLI mode (`fpr watch app.fpr --module view=mod/view.fpr -- --port=0`)
    // =========================================================================
    await test('2. Explicit CLI --module name=path.fpr auto-commits, publishes, and hot-reloads', async () => {
      const proj = path.join(tmpDir, 'proj2');
      fs.mkdirSync(path.join(proj, 'mod'), { recursive: true });
      fs.writeFileSync(path.join(proj, 'app.fpr'), appSource, 'utf8');
      fs.writeFileSync(
        path.join(proj, 'mod/view.fpr'),
        'profile base.\nrenderLabel : Int -> String .\nrenderLabel n = "cli-v1:{n}".\n',
        'utf8'
      );

      const srv = await startWatch(proj, ['app.fpr', '--module', 'view=mod/view.fpr', '--', '--port=0'], {
        LIVE_RELOAD_STORE: path.join(proj, 'state.kvlog'),
      });
      try {
        const ws = await openWs(srv.port);
        try {
          await ws.waitFor((f) => f.isRender && f.html.includes('cli-v1:0'));
          ws.send({ msg: '=["Inc"]', arg: '' });
          await ws.waitFor((f) => f.isRender && f.html.includes('cli-v1:1'));

          writeAtomic(
            path.join(proj, 'mod/view.fpr'),
            'profile base.\nrenderLabel : Int -> String .\nrenderLabel n = "cli-v2:{n}".\n'
          );
          const fV2 = await ws.waitFor((f) => f.isRender && f.html.includes('cli-v2:1'), 20000);
          assert(fV2.html.includes('cli-v2:1'));
          assert(!ws.isClosed);
        } finally {
          ws.close();
        }
      } finally {
        await srv.stop();
      }
    });

    await test('3. Failed module groups roll back and retry without losing earlier attachments', async () => {
      const cwd = fs.mkdtempSync(path.join(tmpDir, 'group-'));
      const env = { ...process.env, FPR_HOME: REPO };
      for (const name of ['prior', 'first', 'second']) {
        fs.writeFileSync(path.join(cwd, name + '.fpr'),
          `profile base.\nlabel : Int -> String .\nlabel n = "${name}:{n}".\n`);
        execFileSync(FPR, ['publish', name + '.fpr'], { cwd, env, stdio: 'pipe' });
      }
      const store = path.join(cwd, '.fpr');
      const journals = fs.readdirSync(store).filter(f => /^publications\..+\.tsv$/.test(f));
      assert.equal(journals.length, 1);
      const bin = path.join(cwd, 'retry');
      execFileSync(FPR, ['build', path.join(REPO, 'tests/livereload_many.fpr'), '-o', bin],
        { cwd, env, stdio: 'pipe' });
      const output = execFileSync(bin, [], {
        cwd, encoding: 'utf8', env: { ...env, FPR_RELOAD_JOURNAL: path.join(store, journals[0]) },
      });
      assert.match(output, /group retry passed/);
    });

    // =========================================================================
    // 4. What an editor does to a running watch. Each step used to end the
    //    session: the undo was refused for as long as the text stayed one the
    //    app had loaded, the second save left a stored source no later commit
    //    accepted, and the stop left a lock that kept the next watch from starting.
    // =========================================================================
    await test('4. An undo, a second save during a publication, and a stop in the middle of one', async () => {
      const proj = path.join(tmpDir, 'proj4');
      const file = path.join(proj, 'src/view.fpr');
      const store = path.join(proj, '.fpr/store');
      const view = (tag) => `profile base.\nrenderLabel : Int -> String .\nrenderLabel n = "${tag}:count={n}".\n`;
      const shows = (tag) => (f) => f.isRender && f.html.includes(`${tag}:count=0`);
      // A bare timeout does not say which of the steps it was.
      const reach = async (ws, tag, step, timeoutMs) => {
        try {
          await ws.waitFor(shows(tag), timeoutMs);
        } catch (e) {
          throw new Error(`${step}: the page never showed ${tag} (${e.message})`);
        }
      };
      const unfinished = () => fs.readdirSync(store).filter((name) => name.endsWith('.module-build'));
      const env = { LIVE_RELOAD_STORE: path.join(proj, 'state.kvlog') };
      reloadProject(proj, appSource, view('v1'));

      const first = await startWatch(proj, ['--', '--port=0'], env);
      try {
        const ws = await openWs(first.port);
        try {
          await reach(ws, 'v1', 'the first page', 15000);
          // An undo: the text goes back to one the app has loaded, so the host
          // hands the app an image it already holds.
          writeAtomic(file, view('v2'));
          await reach(ws, 'v2', 'a save', 20000);
          writeAtomic(file, view('v1'));
          await reach(ws, 'v1', 'an undo', 20000);
          // A second save while the first is being published.
          writeAtomic(file, view('v3'));
          await sleep(250);
          writeAtomic(file, view('v4'));
          await reach(ws, 'v4', 'a second save during a publication', 30000);
          assert(!ws.isClosed, 'WebSocket must stay open across the saves');
        } finally {
          ws.close();
        }
        // Stopped while the image of v5 is being built.
        writeAtomic(file, view('v5'));
        await until(() => unfinished().length > 0, 20000, 'the image build of v5 to begin');
      } finally {
        await first.stop();
      }
      assert.deepEqual(unfinished(), [], 'a stopped watch must not leave an unfinished image');

      // No lock is left: the watch starts again and serves the last save.
      const second = await startWatch(proj, ['--', '--port=0'], env);
      try {
        const ws = await openWs(second.port);
        try {
          await reach(ws, 'v5', 'the watch started again', 20000);
        } finally {
          ws.close();
        }
      } finally {
        await second.stop();
      }
    });

    console.log(`\ncheck_live_reload: all ${passed} test groups passed`);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

runTests().then(() => process.exit(0)).catch((err) => {
  console.error('\nFAILED:', err);
  process.exit(1);
});
