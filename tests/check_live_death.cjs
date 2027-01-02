#!/usr/bin/env node
// A live session whose writer or reader fails (std/live `_attended`) in a real
// browser, on one and four harts.  tests/livedeath.fpr has a view that fails
// for one session and a decoder that fails on one message.  After each, the
// page must lose its socket, connect again and work, a second page must be
// untouched, and the app must have heard Left once for each session lost.
// NODE_PATH may point to Playwright; CHROME_BIN may select an installed Chromium.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {execFileSync, spawn} = require('node:child_process');
const root = path.resolve(__dirname, '..');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-live-death-'));
const binary = path.join(tmp, 'livedeath');
const env = {...process.env, FPR_HOME: root, XDG_CACHE_HOME: process.env.XDG_CACHE_HOME || path.join(tmp, 'cache')};
const pause = ms => new Promise(r => setTimeout(r, ms));
(async () => {
  let browser;
  try {
    execFileSync(path.join(root, 'fpr'), ['build', 'tests/livedeath.fpr', '-o', binary], {cwd: root, env, timeout: 180000, stdio: 'pipe'});
    browser = await chromium.launch({headless: true, ...(process.env.CHROME_BIN ? {executablePath: process.env.CHROME_BIN} : {})});
    for (const harts of ['1', '4']) {
      const directory = path.join(tmp, 'live-' + harts); fs.mkdirSync(directory);
      const server = spawn(binary, [], {cwd: directory, env: {...env, FPR_HARTS: harts}, stdio: ['ignore', 'pipe', 'pipe']});
      let logs = '';
      const pages = [];
      server.stderr.on('data', data => { logs = (logs + data).slice(-8000); });
      try {
        const port = await new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error('startup timeout: ' + logs)), 20000);
          let output = '';
          server.stdout.on('data', data => { output += data; const m = output.match(/ready (\d+)/); if (m) { clearTimeout(timer); resolve(Number(m[1])); } });
          server.once('exit', code => { clearTimeout(timer); reject(new Error('server exited ' + code + ': ' + logs)); });
        });
        // a page, and how many sockets it has opened and had closed
        const open = async () => {
          const page = await browser.newPage();
          const seen = {page, opened: 0, closed: 0, errors: []};
          page.on('pageerror', e => seen.errors.push(e.message));
          page.on('websocket', ws => { seen.opened++; ws.on('close', () => seen.closed++); });
          await page.goto('http://127.0.0.1:' + port);
          pages.push(seen);
          return seen;
        };
        const shows = (seen, id, want) => seen.page.waitForFunction(([i, w]) => document.getElementById(i).textContent === w, [id, String(want)], {timeout: 10000});
        const again = async (seen, sockets) => {
          for (let i = 0; i < 200 && seen.opened < sockets; i++) await pause(50);
          assert.equal(seen.opened, sockets, 'the page connected again');
          assert.equal(seen.closed, sockets - 1, 'and its old socket was closed');
        };
        const one = await open(), two = await open();
        await shows(one, 'count', 0); await shows(two, 'count', 0);
        await one.page.locator('#bump').click();
        await shows(one, 'count', 1); await shows(two, 'count', 1);

        // the writer fails: the view cannot draw this session
        await one.page.locator('#break').click();
        await again(one, 2);
        await shows(one, 'left', 1);
        await shows(two, 'left', 1);
        await one.page.locator('#bump').click();
        await shows(one, 'count', 2); await shows(two, 'count', 2);

        // the reader fails: the decoder cannot read this message
        await one.page.locator('#snap').click();
        await again(one, 3);
        await shows(one, 'left', 2);
        await shows(two, 'left', 2);
        await one.page.locator('#bump').click();
        await shows(one, 'count', 3); await shows(two, 'count', 3);
        // the waiting mark of the lost frames went with their sockets
        await one.page.waitForFunction(() => document.getElementById('lv-busy').hidden);

        // the other page kept its one socket throughout, and the server is up
        assert.equal(two.opened, 1); assert.equal(two.closed, 0);
        assert.equal(server.exitCode, null, 'the server is still running');
        assert.deepEqual(one.errors.concat(two.errors), []);
        console.log('live session lost on ' + harts + ' hart' + (harts === '1' ? '' : 's') + ': PASS');
      } catch (e) {
        throw new Error(e.message + '\nserver: ' + logs);
      } finally {
        for (const seen of pages) await seen.page.close();
        server.kill();
      }
    }
  } finally {
    if (browser) await browser.close();
    fs.rmSync(tmp, {recursive: true, force: true});
  }
})().catch(e => { console.error(e.message); process.exit(1); });
