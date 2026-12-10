#!/usr/bin/env node
// std/signkey end to end, against examples/signkey.fpr built and started here:
//   - the page's script (std/livejs and std/signkey) passes `node --check`;
//   - a fresh page has no key; "Make a key" makes one (WebCrypto Ed25519) and
//     the session hears its public key;
//   - "Sign in": the session's challenge is signed in the browser and checked
//     with std/ed25519 on the server;
//   - the key is still there after a reload (IndexedDB);
//   - a forged signature (sent as the page would) is refused;
//   - "Save the key file" downloads it; "Forget the key" leaves none; the file
//     input restores the same key, and signing in works again;
//   - a key file that does not match its public key is refused.
//   node tests/check_live_signkey.cjs /path/to/built-signkey
// NODE_PATH may point at a Playwright installation; CHROME_BIN at a browser.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawn, spawnSync} = require('node:child_process');

const pass = (what) => console.log('PASS ' + what);

function started(server, logs) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('server startup timeout: ' + logs())), 20000);
    let out = '';
    server.stdout.on('data', (b) => {
      out = (out + b).slice(-8000);
      const match = out.match(/ready (\d+)/);
      if (match) { clearTimeout(timer); resolve(Number(match[1])); }
    });
    server.once('error', (e) => { clearTimeout(timer); reject(e); });
    server.once('exit', (code) => { clearTimeout(timer); reject(new Error('server exited ' + code + ': ' + logs())); });
  });
}

const text = (page) => page.evaluate(() => document.body.innerText);
const heard = (page, t, timeout) => page.waitForFunction((x) => document.body.innerText.includes(x), t, {timeout: timeout || 15000})
  .catch(async () => { throw new Error('the page never showed "' + t + '": ' + (await text(page)).slice(0, 600)); });
const keyShown = async (page) => (await text(page)).match(/Key\s+([0-9a-f]{64}|none)/)[1];

async function main() {
  const binary = process.argv[2];
  if (!binary) { console.error('usage: node tests/check_live_signkey.cjs /path/to/built-signkey'); process.exit(2); }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'signkey-'));
  let logs = '';
  const server = spawn(path.resolve(binary), ['--port=0', '--store=' + path.join(dir, 'live.kvlog')], {stdio: ['ignore', 'pipe', 'pipe']});
  server.stdout.on('data', (b) => { logs = (logs + b).slice(-8000); });
  server.stderr.on('data', (b) => { logs = (logs + b).slice(-8000); });
  let browser;
  try {
    const port = await started(server, () => logs);
    const url = 'http://127.0.0.1:' + port + '/';

    // the script, as the page has it
    const html = await (await fetch(url)).text();
    const scripts = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map((m) => m[1]).filter((s) => s.includes('SIGNKEY'));
    assert.equal(scripts.length, 1, 'one script carries std/signkey');
    const file = path.join(dir, 'page.js');
    fs.writeFileSync(file, scripts[0]);
    const checked = spawnSync(process.execPath, ['--check', file], {encoding: 'utf8'});
    assert.equal(checked.status, 0, checked.stderr);
    pass('the page\'s script passes node --check');

    browser = await chromium.launch(process.env.CHROME_BIN ? {executablePath: process.env.CHROME_BIN} : {});
    const context = await browser.newContext({acceptDownloads: true});
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', (e) => errors.push(String(e)));
    await page.goto(url);
    await heard(page, 'This page has no key.');
    assert.equal(await keyShown(page), 'none');
    pass('a fresh page has no key');

    await page.getByRole('button', {name: 'Make a key'}).click();
    await heard(page, 'This page has a key.');
    const pub = await keyShown(page);
    assert.match(pub, /^[0-9a-f]{64}$/);
    pass('Make a key: the session heard ' + pub.slice(0, 12) + '…');

    await page.getByRole('button', {name: 'Sign in'}).click();
    await heard(page, 'Signed in.');
    assert.ok((await text(page)).includes('Signed in as\n' + pub.slice(0, 12)) || (await text(page)).includes(pub.slice(0, 12)));
    pass('Sign in: the browser signed the challenge and std/ed25519 accepted it');

    await page.reload();
    await heard(page, 'This page has a key.');
    assert.equal(await keyShown(page), pub);
    pass('the key survives a reload (IndexedDB)');

    // a forged signature: the page's WebCrypto answers zeros for the session's challenge
    await page.evaluate(() => {
      window.__sign = crypto.subtle.sign;
      crypto.subtle.sign = async () => new Uint8Array(64).buffer;
    });
    await page.getByRole('button', {name: 'Sign in'}).click();
    await heard(page, 'That signature is refused.');
    await page.evaluate(() => { crypto.subtle.sign = window.__sign; });
    await page.getByRole('button', {name: 'Sign in'}).click();
    await heard(page, 'Signed in.');
    pass('a forged signature is refused; the real one then signs in');

    const [download] = await Promise.all([page.waitForEvent('download'), page.getByRole('button', {name: 'Save the key file'}).click()]);
    const keyFile = path.join(dir, 'key.json');
    await download.saveAs(keyFile);
    const saved = JSON.parse(fs.readFileSync(keyFile, 'utf8'));
    assert.equal(saved.v, 1);
    assert.equal(saved.algorithm, 'Ed25519');
    assert.equal(saved.public, pub);
    assert.equal(download.suggestedFilename(), 'example-key.json');
    pass('Save the key file: ' + download.suggestedFilename() + ' names the same public key');

    await page.getByRole('button', {name: 'Forget the key'}).click();
    await heard(page, 'This page has no key.');
    await page.reload();
    await heard(page, 'This page has no key.');
    pass('Forget the key: none after a reload');

    await page.setInputFiles('#restore', keyFile);
    await heard(page, 'This page has a key.');
    assert.equal(await keyShown(page), pub);
    await page.getByRole('button', {name: 'Sign in'}).click();
    await heard(page, 'Signed in.');
    pass('the key file restores the same key, and it signs in');

    const bad = path.join(dir, 'bad.json');
    fs.writeFileSync(bad, JSON.stringify({...saved, public: '00'.repeat(32)}));
    await page.setInputFiles('#restore', bad);
    await heard(page, 'does not match its public key');
    assert.equal(await keyShown(page), pub);
    pass('a key file that does not match its public key is refused');

    assert.deepEqual(errors, []);
    pass('no page errors');
  } finally {
    if (browser) await browser.close();
    server.kill();
  }
}

main().catch((e) => { console.error('FAIL ' + (e && e.stack || e)); process.exit(1); });
