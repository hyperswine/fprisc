#!/usr/bin/env node
// The waiting mark of a live page (std/livejs `busy`, std/live `Settle`) in a
// real browser, on one and four harts.  The check stands between the page and
// the server and holds the server's frames back when it wants a slow answer:
// a fast answer shows no mark, a slow one shows it from about 300 ms until the
// acknowledgement, a message that changes nothing is acknowledged like any
// other, and a socket that closes takes the mark with it.
// NODE_PATH may point to Playwright; CHROME_BIN may select an installed Chromium.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {execFileSync, spawn} = require('node:child_process');
const root = path.resolve(__dirname, '..');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-live-busy-'));
const binary = path.join(tmp, 'livebusy');
const env = {...process.env, FPR_HOME: root, XDG_CACHE_HOME: process.env.XDG_CACHE_HOME || path.join(tmp, 'cache')};
const pause = ms => new Promise(r => setTimeout(r, ms));
(async () => {
  let browser;
  try {
    execFileSync(path.join(root, 'fpr'), ['build', 'tests/livebusy.fpr', '-o', binary], {cwd: root, env, timeout: 180000, stdio: 'pipe'});
    browser = await chromium.launch({headless: true, ...(process.env.CHROME_BIN ? {executablePath: process.env.CHROME_BIN} : {})});
    for (const harts of ['1', '4']) {
      const directory = path.join(tmp, 'live-' + harts); fs.mkdirSync(directory);
      const server = spawn(binary, [], {cwd: directory, env: {...env, FPR_HARTS: harts}, stdio: ['ignore', 'pipe', 'pipe']});
      let logs = '', page;
      server.stderr.on('data', data => { logs = (logs + data).slice(-8000); });
      try {
        const port = await new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error('startup timeout: ' + logs)), 20000);
          let output = '';
          server.stdout.on('data', data => { output += data; const m = output.match(/ready (\d+)/); if (m) { clearTimeout(timer); resolve(Number(m[1])); } });
          server.once('exit', code => { clearTimeout(timer); reject(new Error('server exited ' + code + ': ' + logs)); });
        });
        page = await browser.newPage();
        const errors = []; page.on('pageerror', e => errors.push(e.message));
        // the socket in the middle: one entry per connection the page makes
        const sockets = [];
        let hold = false;
        await page.routeWebSocket(/\/ws\?/, ws => {
          const upstream = ws.connectToServer();
          const socket = {ws, sent: 0, done: 0, held: []};
          sockets.push(socket);
          ws.onMessage(m => { socket.sent++; upstream.send(m); });
          upstream.onMessage(m => {
            const forward = () => { try { const d = JSON.parse(m).done; if (typeof d === 'number') socket.done = d; } catch (_) {} ws.send(m); };
            if (hold) socket.held.push(forward); else forward();
          });
        });
        const release = () => { hold = false; for (const s of sockets) { for (const f of s.held) f(); s.held = []; } };
        // every time the mark is shown, counted where a short showing cannot be missed
        await page.addInitScript(() => {
          window.__marks = 0;
          new MutationObserver(list => { for (const r of list) if (r.target.id === 'lv-busy' && !r.target.hidden) window.__marks++; })
            .observe(document, {attributes: true, attributeFilter: ['hidden'], subtree: true});
        });
        const marks = () => page.evaluate(() => window.__marks);
        const count = want => page.waitForFunction(w => document.getElementById('count').textContent === w, String(want));
        const busy = () => page.evaluate(() => [!document.getElementById('lv-busy').hidden, document.getElementById('lv-root').hasAttribute('aria-busy')]);
        const settled = () => page.waitForFunction(() => document.getElementById('lv-busy').hidden);
        const shown = () => page.waitForFunction(() => !document.getElementById('lv-busy').hidden, null, {timeout: 2000});
        await page.goto('http://127.0.0.1:' + port);
        await count(0);

        // answered at once: no mark, for a change and for none
        await page.locator('#bump').click();
        await count(1);
        await page.locator('#nothing').click();
        await pause(600);
        assert.equal(await marks(), 0, 'a fast answer shows no mark');
        assert.deepEqual(await busy(), [false, false]);

        // a slow change: nothing for the first moments, then the mark until the answer
        hold = true;
        await page.locator('#bump').click();
        await pause(150);
        assert.deepEqual(await busy(), [false, false], 'a wait under 300 ms shows nothing');
        await shown();
        assert.deepEqual(await busy(), [true, true]);
        assert.equal(await page.locator('#lv-busy').getAttribute('role'), 'status');
        assert.equal(await page.locator('#lv-busy').evaluate(el => getComputedStyle(el).position), 'fixed');
        // a second click while waiting: still one mark
        await page.locator('#bump').click();
        await pause(400);
        assert.equal(await marks(), 1);
        release();
        await count(3);
        await settled();
        assert.deepEqual(await busy(), [false, false]);

        // a slow message that changes nothing is acknowledged too: the mark goes
        hold = true;
        await page.locator('#nothing').click();
        await shown();
        release();
        await settled();
        assert.equal(await marks(), 2);
        assert.equal(await page.locator('#count').textContent(), '3');

        // every frame the page sent on this socket was acknowledged, by number
        await page.waitForFunction(() => true);
        assert.ok(sockets[0].sent >= 5, 'the page sent its clicks: ' + sockets[0].sent);
        for (let i = 0; i < 40 && sockets[0].done < sockets[0].sent; i++) await pause(50);
        assert.equal(sockets[0].done, sockets[0].sent, 'the last acknowledgement names the last frame');

        // a socket that closes while the page waits takes the mark with it;
        // the page connects again and works
        hold = true;
        await page.locator('#bump').click();
        await shown();
        const before = sockets.length;
        hold = false; sockets[0].held = [];
        await sockets[0].ws.close({code: 1011, reason: 'test'});
        await settled();
        for (let i = 0; i < 100 && sockets.length === before; i++) await pause(50);
        assert.equal(sockets.length, before + 1, 'the page connected again');
        await count(4);   // the server had the click; the new socket's first page shows it
        await page.locator('#bump').click();
        await count(5);
        await settled();
        assert.deepEqual(errors, []);
        console.log('live busy mark on ' + harts + ' hart' + (harts === '1' ? '' : 's') + ': PASS');
      } catch (e) {
        throw new Error(e.message + '\nserver: ' + logs);
      } finally {
        if (page) await page.close();
        server.kill();
      }
    }
  } finally {
    if (browser) await browser.close();
    fs.rmSync(tmp, {recursive: true, force: true});
  }
})().catch(e => { console.error(e.message); process.exit(1); });
