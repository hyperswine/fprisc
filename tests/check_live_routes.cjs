#!/usr/bin/env node
// std/live's routes, end to end, against examples/routes.fpr built and started
// here: the first paint of an address (with and without scripts), View.nav
// links that keep the document, back and forward, Live.Visit, titles, the
// first paint's status (404 for nothing there), 431 and 408 for heads that
// never end, and a
// route handler that keeps a pipelined keep-alive connection.
//   node tests/check_live_routes.cjs /path/to/built-routes
// NODE_PATH may point at a Playwright installation; CHROME_BIN at a browser.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const net = require('node:net');
const path = require('node:path');
const {spawn} = require('node:child_process');

function started(server, logs) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('server startup timeout: ' + logs())), 20000);
    let out = '';
    server.stdout.on('data', b => {
      out = (out + b).slice(-8000);
      const match = out.match(/ready (\d+)/);
      if (match) { clearTimeout(timer); resolve(Number(match[1])); }
    });
    server.once('error', e => { clearTimeout(timer); reject(e); });
    server.once('exit', code => { clearTimeout(timer); reject(new Error('server exited ' + code + ': ' + logs())); });
  });
}

// raw bytes over one connection: everything the server sends until it is quiet
function exchange(port, chunks) {
  return new Promise((resolve, reject) => {
    const sock = net.connect(port, '127.0.0.1');
    let got = '', step = 0, timer = null;
    const quiet = () => { clearTimeout(timer); timer = setTimeout(next, 400); };
    const next = () => { if (step < chunks.length) { sock.write(chunks[step++]); quiet(); } else { sock.destroy(); resolve(got); } };
    sock.on('connect', next);
    sock.on('data', b => { got += b.toString(); quiet(); });
    sock.on('close', () => { clearTimeout(timer); resolve(got); });
    sock.on('error', reject);
  });
}

// write `text`, then everything the server sends until it closes (or `ms`)
function untilClosed(port, text, ms) {
  return new Promise((resolve, reject) => {
    const sock = net.connect(port, '127.0.0.1');
    let got = '';
    const timer = setTimeout(() => { sock.destroy(); resolve(got); }, ms);
    sock.on('connect', () => sock.write(text));
    sock.on('data', b => { got += b.toString(); });
    sock.on('close', () => { clearTimeout(timer); resolve(got); });
    sock.on('error', e => { if (e.code === 'ECONNRESET' || e.code === 'EPIPE') { clearTimeout(timer); resolve(got); } else reject(e); });
  });
}

(async () => {
  const binary = process.argv[2];
  if (!binary) throw new Error('usage: node tests/check_live_routes.cjs /path/to/built-routes');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-live-routes-'));
  const server = spawn(path.resolve(binary), ['--port=0', '--store=' + path.join(dir, 'store.kvlog')], {stdio: ['ignore', 'pipe', 'pipe']});
  let logs = '', browser;
  server.stderr.on('data', b => { logs = (logs + b).slice(-8000); });
  try {
    const port = await started(server, () => logs);
    const url = 'http://127.0.0.1:' + port;

    // the route handler: two pipelined requests answered in order on one
    // connection, then a page on the same connection (the handler gave it back)
    const raw = await exchange(port, [
      'GET /raw/one HTTP/1.1\r\nHost: x\r\n\r\nGET /raw/two HTTP/1.1\r\nHost: x\r\n\r\n',
      'GET /item/4 HTTP/1.1\r\nHost: x\r\n\r\n']);
    assert.ok(raw.indexOf('raw one') >= 0 && raw.indexOf('raw two') > raw.indexOf('raw one'), 'pipelined handler answers, in order: ' + raw.slice(0, 300));
    assert.match(raw, /<title>Item 4<\/title>/, 'a page after the handler, on its connection');
    console.log('Route handler: pipelined requests answered in order, the connection given back and carrying a page: PASS');

    // the first paint's status (Live.serveRoutedStatus): an address with
    // nothing at it is a 404 that still carries its page
    const missing = await exchange(port, ['GET /nowhere HTTP/1.1\r\nHost: x\r\n\r\n']);
    assert.match(missing, /^HTTP\/1\.1 404 /, 'a missing address: ' + missing.slice(0, 120));
    assert.match(missing, /<title>Not found<\/title>/, 'the 404 carries its page');
    const found = await exchange(port, ['GET /item/1 HTTP/1.1\r\nHost: x\r\n\r\n']);
    assert.match(found, /^HTTP\/1\.1 200 /, 'an item: ' + found.slice(0, 120));
    console.log('Status: a missing address is a 404 with its page, an item a 200: PASS');

    // a head that never ends: over 64 KiB is a 431, one that stalls a 408
    const huge = await untilClosed(port, 'GET / HTTP/1.1\r\nHost: x\r\nX-Big: ' + 'a'.repeat(70000), 5000);
    assert.match(huge, /^HTTP\/1\.1 431 /, 'an oversized head: ' + huge.slice(0, 120));
    const slow = await untilClosed(port, 'GET / HTTP/1.1\r\nHost: x\r\n', 15000);
    assert.match(slow, /^HTTP\/1\.1 408 /, 'a stalled head: ' + slow.slice(0, 120));
    const idle = await untilClosed(port, '', 15000);
    assert.equal(idle, '', 'an idle connection ends without an answer');
    console.log('Heads: an oversized head is a 431, a stalled one a 408, an idle connection just ends: PASS');

    browser = await chromium.launch({headless: true, ...(process.env.CHROME_BIN ? {executablePath: process.env.CHROME_BIN} : {})});

    // without scripts: the address's page as HTML, links as plain links
    const bare = await browser.newContext({javaScriptEnabled: false});
    const still = await bare.newPage();
    await still.goto(url + '/item/2');
    assert.equal(await still.title(), 'Item 2');
    assert.match(await still.locator('#lv-root').innerText(), /This is item 2 of 5\./);
    await still.getByText('Next').click();
    await still.waitForURL(url + '/item/3');
    assert.match(await still.locator('#lv-root').innerText(), /This is item 3 of 5\./);
    await bare.close();
    console.log('Without scripts: the first paint is the routed page, and a nav link loads the next address: PASS');

    const context = await browser.newContext();
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    await page.goto(url + '/item/2');
    assert.equal(await page.title(), 'Item 2');
    await page.waitForFunction(() => document.getElementById('lv-root').innerText.includes('This is item 2 of 5.'));
    // the session is up when the client state answers a click
    await page.getByRole('button', {name: 'Count'}).click();
    await page.getByRole('button', {name: 'Count'}).click();
    await page.waitForFunction(() => document.getElementById('lv-root').innerText.includes('2'));
    await page.evaluate(() => { window.__marker = 'same document'; });

    // a nav link: no new document, the address and title change, client state stays
    await page.getByText('Next').click();
    await page.waitForFunction(() => location.pathname === '/item/3' && document.getElementById('lv-root').innerText.includes('This is item 3 of 5.'));
    await page.waitForFunction(() => document.title === 'Item 3');
    assert.equal(await page.evaluate(() => window.__marker), 'same document');
    assert.match(await page.locator('#lv-root').innerText(), /Count\s*2/);

    await page.getByText('Nowhere').click();
    await page.waitForFunction(() => location.pathname === '/nowhere' && document.title === 'Not found');
    assert.match(await page.locator('#lv-root').innerText(), /Nothing is at \/nowhere\./);
    console.log('Nav links: the session renders the address, the title follows, the document and its client state stay: PASS');

    // back and forward
    await page.goBack();
    await page.waitForFunction(() => location.pathname === '/item/3' && document.getElementById('lv-root').innerText.includes('This is item 3 of 5.'));
    await page.waitForFunction(() => document.title === 'Item 3');
    await page.goBack();
    await page.waitForFunction(() => location.pathname === '/item/2' && document.getElementById('lv-root').innerText.includes('This is item 2 of 5.'));
    await page.goForward();
    await page.waitForFunction(() => location.pathname === '/item/3' && document.getElementById('lv-root').innerText.includes('This is item 3 of 5.'));
    assert.equal(await page.evaluate(() => window.__marker), 'same document');
    console.log('Back and forward: each history entry renders its page, in the same document: PASS');

    // Live.Visit: the server moves the page to the next item, and the address
    // goes onto the history (back returns to the page it left)
    await page.getByRole('button', {name: 'Somewhere else'}).click();
    await page.waitForFunction(() => location.pathname === '/item/4' && document.getElementById('lv-root').innerText.includes('This is item 4 of 5.'));
    await page.waitForFunction(() => document.title === 'Item 4');
    assert.equal(await page.evaluate(() => window.__marker), 'same document');
    await page.goBack();
    await page.waitForFunction(() => location.pathname === '/item/3' && document.getElementById('lv-root').innerText.includes('This is item 3 of 5.'));
    assert.equal(await page.evaluate(() => window.__marker), 'same document');
    console.log('Live.Visit: the address is pushed and the session renders it, in the same document; back returns: PASS');

    // an address opened directly joins at that page: the session's first page is routed
    const second = await context.newPage();
    await second.goto(url + '/item/5');
    await second.waitForFunction(() => document.getElementById('lv-root').innerText.includes('The last one.'));
    await second.getByRole('button', {name: 'Count'}).click();
    await second.waitForTimeout(300);
    assert.match(await second.locator('#lv-root').innerText(), /This is item 5 of 5\./, 'the session kept the routed page after joining');
    assert.deepEqual(errors, []);
    console.log('Joining at an address: the session starts on that page: PASS');
  } finally {
    if (browser) await browser.close();
    server.kill();
    fs.rmSync(dir, {recursive: true, force: true});
  }
})().catch(e => { console.error(e); process.exit(1); });
