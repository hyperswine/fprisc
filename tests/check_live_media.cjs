#!/usr/bin/env node
// std/media end to end, against examples/media.fpr built and started here on a
// content-addressed store made here with ffmpeg (HLS fMP4: two video
// renditions and an audio group, a progressive file, a poster, WebVTT captions
// and a sprite sheet, each stored under its SHA-256):
//   - the route handlers: objects with Range, only those the index names;
//   - the page's script (std/livejs and std/media) passes `node --check`;
//   - without scripts: the browser's own controls and the progressive file;
//   - with them: the engine takes the owned video over and keeps it through
//     the session's frames, the controls are bound to the Player record and
//     acknowledge input within 50 ms, MSE plays, the ABR switches, the CC
//     button and the c key show and hide the captions, the keys seek and pause, the session hears transitions and commands the player;
//   - a segment that does not hash to its name is an error, and Retry plays;
//   - playback goes on while the socket is down, and the session hears what
//     it missed when it is back;
//   - opt-in reports: none without consent, the marks with it, sent as the
//     page hides, naming nothing;
//   - a page without the video stops its player.
//   node tests/check_live_media.cjs /path/to/built-media
// NODE_PATH may point at a Playwright installation; CHROME_BIN at a browser.
// Needs ffmpeg (with libx264 and aac) on PATH: without it the check says SKIP.
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawn, execFileSync, spawnSync} = require('node:child_process');

const pass = (what) => console.log('PASS ' + what);

function sha256(bytes) { return crypto.createHash('sha256').update(bytes).digest('hex'); }

// ---- the store ----------------------------------------------------------------
function makeStore(dir) {
  const work = path.join(dir, 'work');
  const objects = path.join(dir, 'o');
  fs.mkdirSync(work, {recursive: true});
  fs.mkdirSync(objects, {recursive: true});
  const ff = (args) => execFileSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', ...args], {cwd: work, stdio: ['ignore', 'ignore', 'pipe']});
  ff(['-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30:duration=12', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=12',
    '-c:v', 'libx264', '-preset', 'veryfast', '-pix_fmt', 'yuv420p', '-g', '60', '-keyint_min', '60', '-sc_threshold', '0',
    '-c:a', 'aac', '-b:a', '96k', '-shortest', 'source.mp4']);
  ff(['-i', 'source.mp4', '-map', '0:v', '-map', '0:v', '-map', '0:a', '-c:v', 'libx264', '-preset', 'veryfast', '-profile:v', 'main',
    '-pix_fmt', 'yuv420p', '-g', '60', '-keyint_min', '60', '-sc_threshold', '0',
    '-filter:v:0', 'scale=320:180', '-b:v:0', '250k', '-maxrate:v:0', '300k', '-bufsize:v:0', '500k',
    '-filter:v:1', 'scale=640:360', '-b:v:1', '900k', '-maxrate:v:1', '1000k', '-bufsize:v:1', '1800k', '-c:a', 'aac', '-b:a', '96k',
    '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', 'init.mp4',
    '-hls_segment_filename', 's%v/seg%03d.m4s', '-master_pl_name', 'master.m3u8',
    '-var_stream_map', 'v:0,agroup:aud v:1,agroup:aud a:0,agroup:aud,default:yes', 's%v/media.m3u8']);
  ff(['-i', 'source.mp4', '-c', 'copy', '-movflags', '+faststart', 'progressive.mp4']);
  ff(['-ss', '1', '-i', 'source.mp4', '-frames:v', '1', '-q:v', '4', 'poster.jpg']);
  ff(['-i', 'source.mp4', '-vf', 'fps=1,scale=80:45,tile=4x3', '-frames:v', '1', '-q:v', '5', 'sprite.jpg']);
  fs.writeFileSync(path.join(work, 'captions.vtt'), 'WEBVTT\n\n00:00.000 --> 00:04.000\nA test card\n\n00:04.000 --> 00:12.000\nStill a test card\n');
  const types = {};
  const store = (file, type) => {
    const bytes = fs.readFileSync(path.join(work, file));
    const hash = sha256(bytes);
    fs.writeFileSync(path.join(objects, hash), bytes);
    types[hash] = type;
    return hash;
  };
  const segments = {};
  // a media playlist with its init segment and segments named by hash
  const mediaPlaylist = (sub) => {
    const audio = sub === 's2';
    segments[sub] = [];
    const text = fs.readFileSync(path.join(work, sub, 'media.m3u8'), 'utf8');
    const out = text.split('\n').map((line) => {
      if (line.startsWith('#EXT-X-MAP:')) {
        const uri = /URI="([^"]+)"/.exec(line)[1];
        return '#EXT-X-MAP:URI="' + store(path.join(sub, uri), audio ? 'audio/mp4' : 'video/mp4') + '"';
      }
      if (line && !line.startsWith('#')) {
        const hash = store(path.join(sub, line), audio ? 'audio/mp4' : 'video/iso.segment');
        segments[sub].push(hash);
        return hash;
      }
      return line;
    }).join('\n');
    const named = path.join(sub, 'media.hashed.m3u8');
    fs.writeFileSync(path.join(work, named), out);
    return store(named, 'application/vnd.apple.mpegurl');
  };
  const media = {s0: mediaPlaylist('s0'), s1: mediaPlaylist('s1'), s2: mediaPlaylist('s2')};
  let master = fs.readFileSync(path.join(work, 'master.m3u8'), 'utf8');
  for (const sub of Object.keys(media)) master = master.split(sub + '/media.m3u8').join(media[sub]);
  fs.writeFileSync(path.join(work, 'master.hashed.m3u8'), master);
  const index = {
    manifest: store('master.hashed.m3u8', 'application/vnd.apple.mpegurl'),
    progressive: store('progressive.mp4', 'video/mp4'),
    poster: store('poster.jpg', 'image/jpeg'),
    captions: store('captions.vtt', 'text/vtt'),
    sprite: store('sprite.jpg', 'image/jpeg'),
    duration: 12000, types,
  };
  fs.writeFileSync(path.join(dir, 'index.json'), JSON.stringify(index, null, 1));
  return {index, segments};
}

// ---- the server ---------------------------------------------------------------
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

const marks = (page) => page.evaluate(() => performance.getEntriesByType('mark')
  .filter((m) => m.name.startsWith('media:')).map((m) => ({name: m.name, detail: m.detail || {}})));
const named = (all, name) => all.filter((m) => m.name === name);
const local = (page, name) => page.evaluate((k) => (window.__locals || {})[k], name);
const waitLocal = (page, name, value, timeout) => page.waitForFunction(([k, v]) => (window.__locals || {})[k] === v, [name, value], {timeout: timeout || 15000})
  .catch(async () => { throw new Error('the page\'s ' + name + ' never became ' + value + ' (it is ' + await local(page, name) + ')'); });
const heard = (page, text, timeout) => page.waitForFunction((t) => document.body.innerText.includes(t), text, {timeout: timeout || 15000})
  .catch(async () => { throw new Error('the session never showed "' + text + '": ' + (await page.evaluate(() => document.body.innerText)).slice(0, 400)); });

// a page that records the client's locals as std/livejs paints them
async function open(browser, url, options) {
  const context = await browser.newContext(Object.assign({viewport: {width: 900, height: 1000}}, options || {}));
  const page = await context.newPage();
  const errors = [];
  page.on('pageerror', (e) => errors.push(e.message));
  page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
  await page.addInitScript(() => {
    window.__link = [];
    document.addEventListener('live:locals', (e) => { window.__locals = e.detail; });
    document.addEventListener('live:disconnected', () => window.__link.push('down'));
    document.addEventListener('live:connected', () => window.__link.push('up'));
  });
  return {context, page, errors, go: () => page.goto(url)};
}

(async () => {
  const binary = process.argv[2];
  if (!binary) throw new Error('usage: node tests/check_live_media.cjs /path/to/built-media');
  if (spawnSync('ffmpeg', ['-version']).status !== 0) {
    console.log('SKIP check_live_media: ffmpeg is not on PATH, and the check makes its media with it');
    return;
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-live-media-'));
  const media = path.join(dir, 'store');
  const {index, segments} = makeStore(media);
  const reportsFile = path.join(dir, 'reports.jsonl');
  const server = spawn(path.resolve(binary), ['--port=0', '--store=' + path.join(dir, 'live.kvlog'), '--media=' + media, '--reports=' + reportsFile],
    {stdio: ['ignore', 'pipe', 'pipe']});
  let logs = '', browser;
  server.stderr.on('data', (b) => { logs = (logs + b).slice(-8000); });
  try {
    const port = await started(server, () => logs);
    const url = 'http://127.0.0.1:' + port;
    const object = (hash) => fs.readFileSync(path.join(media, 'o', hash));

    // ---- route handlers ----
    const progressive = object(index.progressive);
    let res = await fetch(url + '/o/' + index.progressive, {headers: {range: 'bytes=100-199'}});
    assert.equal(res.status, 206, 'a range of the progressive file');
    assert.equal(res.headers.get('content-range'), 'bytes 100-199/' + progressive.length);
    assert.ok(Buffer.from(await res.arrayBuffer()).equals(progressive.subarray(100, 200)), 'the range\'s bytes');
    res = await fetch(url + '/o/' + index.progressive, {headers: {range: 'bytes=-10'}});
    assert.equal(res.status, 206, 'a suffix range');
    assert.ok(Buffer.from(await res.arrayBuffer()).equals(progressive.subarray(progressive.length - 10)), 'the suffix\'s bytes');
    res = await fetch(url + '/o/' + index.manifest);
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('content-type'), 'application/vnd.apple.mpegurl');
    assert.ok(Buffer.from(await res.arrayBuffer()).equals(object(index.manifest)), 'the manifest\'s bytes');
    assert.equal((await fetch(url + '/o/' + '0'.repeat(64))).status, 404, 'an object the index does not name');
    assert.equal((await fetch(url + '/o/..%2Findex.json')).status, 404, 'a path that is not a hash');
    assert.equal((await fetch(url + '/media/reports', {method: 'POST', body: 'not json'})).status, 400, 'a report that is not JSON');
    assert.equal(await (await fetch(url + '/media/reports')).text(), '', 'no report yet');
    pass('route handlers: objects by hash with Range, only those the index names; reports refuse what is not one');

    // ---- the page's script ----
    const html = await (await fetch(url + '/')).text();
    const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
    const appScript = scripts[scripts.length - 1];
    assert.ok(appScript.includes('data-media'), 'the last script is the application\'s');
    const scriptFile = path.join(dir, 'page-script.js');
    fs.writeFileSync(scriptFile, appScript);
    execFileSync(process.execPath, ['--check', scriptFile]);
    pass('the page\'s script (std/livejs and std/media) passes node --check (' + appScript.length + ' bytes)');

    browser = await chromium.launch(process.env.CHROME_BIN ? {executablePath: process.env.CHROME_BIN} : {});

    // ---- without scripts ----
    {
      const {context, page, go} = await open(browser, url, {javaScriptEnabled: false});
      await go();
      const doc = await page.content();
      const tag = /<video[^>]*>/.exec(doc)[0];
      for (const want of [' controls', 'src="/o/' + index.progressive + '"', 'poster="/o/' + index.poster + '"', 'preload="none"', 'data-lv-own="film"', ' playsinline'])
        assert.ok(tag.includes(want), 'the video element has ' + want + ': ' + tag);
      assert.ok(doc.includes('<track kind="captions" src="/o/' + index.captions + '" srclang="en" label="English">'), 'the captions track: ' + (/<track[^>]*>/.exec(doc) || ['none'])[0]);
      assert.equal(await page.locator('[data-media-cmd]').count(), 0, 'std\'s controls are not in the document');
      assert.ok(/<template data-lv-script="">[\s\S]*data-media-cmd/.test(doc), 'they wait in a template');
      await context.close();
      pass('without scripts: the browser\'s own controls, the progressive file, the poster and captions; none of std\'s controls');
    }

    // ---- with scripts: play, controls, keys, the session ----
    // (at 2x: the video is 684 device pixels tall, so the ABR may choose 360p)
    {
      const {context, page, errors, go} = await open(browser, url, {deviceScaleFactor: 2});
      await go();
      await page.waitForSelector('video[data-media]:not([controls])', {timeout: 10000});
      assert.equal(await page.getAttribute('video', 'src'), null, 'the engine took the progressive file away');
      assert.ok(await page.locator('button[aria-label="Play"]').isVisible(), 'the large play button shows');
      assert.ok(!(await page.locator('button[aria-label="Play or pause"]').isVisible()), 'the bar waits for the first play');
      await page.evaluate(() => { document.querySelector('video').__kept = true; });
      await page.click('button[aria-label="Play"]');
      await waitLocal(page, 'player_state', 'Playing');
      await heard(page, 'film: Playing');
      assert.ok(await page.evaluate(() => document.querySelector('video').__kept === true), 'the same video element through the session\'s frames');
      let all = await marks(page);
      const first = named(all, 'media:first-frame');
      assert.equal(first.length, 1, 'one first frame');
      assert.equal(first[0].detail.engine, 'mse', 'MSE plays here');
      assert.ok(first[0].detail.ms < 5000, 'the first frame within 5 s: ' + first[0].detail.ms);
      pass('play: MSE, first frame in ' + first[0].detail.ms + ' ms; the session heard Playing; the owned video kept through its frames');

      await page.waitForFunction(() => performance.getEntriesByName('media:switch').some((m) => m.detail.to === 360), null, {timeout: 15000});
      await page.waitForFunction(() => document.body.innerText.includes('360p'), null, {timeout: 5000});
      assert.equal(await page.evaluate(() => document.querySelector('video').textTracks.length), 1, 'the captions track');
      pass('the application\'s ABR expression switched to 360p, and the page shows the rendition');

      const clock = await page.textContent('[data-media-clock="player_duration"]');
      assert.equal(clock, '0:12', 'the duration, by the clock expression');
      assert.match(await page.textContent('[data-media-clock="player_position"]'), /^0:\d\d$/, 'the position');
      pass('the time: ' + (await page.textContent('[data-media-clock="player_position"]')) + ' / ' + clock + ' (std/clientcalc in the page)');

      // captions: the CC button shows the track, the c key hides it, the video plays on
      await waitLocal(page, 'player_captioned', 'true');
      assert.ok(await page.locator('button[aria-label="Captions"]').isVisible(), 'the CC button, on a video with captions');
      await page.click('button[aria-label="Captions"]');
      await page.waitForFunction(() => document.querySelector('video').textTracks[0].mode === 'showing', null, {timeout: 5000});
      await waitLocal(page, 'player_captions', 'true');
      await page.focus('[data-media-screen]');
      await page.keyboard.press('c');
      await page.waitForFunction(() => document.querySelector('video').textTracks[0].mode !== 'showing', null, {timeout: 5000});
      await waitLocal(page, 'player_captions', 'false');
      assert.ok(await page.evaluate(() => document.querySelector('video').__kept === true && !document.querySelector('video').paused), 'the same video, still playing');
      pass('captions: the CC button shows the track and the c key hides it, the video playing on');

      const before = await page.evaluate(() => document.querySelector('video').currentTime);
      await page.focus('[data-media-screen]');
      await page.keyboard.press('ArrowRight');
      await page.waitForFunction(() => performance.getEntriesByName('media:seek-playing').length >= 1, null, {timeout: 10000});
      const after = await page.evaluate(() => document.querySelector('video').currentTime);
      assert.ok(after > before + 4, 'ArrowRight seeks 5 s: ' + before + ' -> ' + after);
      const seekMs = named(await marks(page), 'media:seek-playing')[0].detail.ms;
      await page.keyboard.press('k');
      await waitLocal(page, 'player_state', 'Paused');
      await heard(page, 'film: Paused');
      assert.ok(await page.evaluate(() => document.querySelector('video').paused), 'the element is paused');
      pass('keys: ArrowRight seeked ' + (after - before).toFixed(1) + ' s and played on in ' + seekMs + ' ms; k paused; the session heard Paused');

      await page.click('text=Jump to 0:06');
      await page.waitForFunction(() => Math.abs(document.querySelector('video').currentTime - 6) < 0.3, null, {timeout: 10000});
      pass('a command from the session (Live.Emit) moved the player to 0:06');

      await page.click('button[aria-label="Mute or unmute"]');
      await page.waitForFunction(() => document.querySelector('video').muted, null, {timeout: 5000});
      await waitLocal(page, 'player_muted', 'true');
      await page.evaluate(() => {
        const s = document.querySelector('input[data-media-volume]');
        s.value = '40';
        s.dispatchEvent(new Event('input', {bubbles: true}));
        s.dispatchEvent(new Event('change', {bubbles: true}));
      });
      await page.waitForFunction(() => Math.abs(document.querySelector('video').volume - 0.4) < 0.01, null, {timeout: 5000});
      assert.equal(await page.evaluate(() => document.querySelector('video').muted), false, 'a volume above 0 unmutes');
      pass('mute and the volume slider act on the element and show in the Player record');

      all = await marks(page);
      const inputs = named(all, 'media:input');
      assert.ok(inputs.length >= 5, 'inputs measured: ' + inputs.length);
      const slow = inputs.filter((m) => !(m.detail.ms < 50));
      assert.equal(slow.length, 0, 'every input acknowledged within 50 ms: ' + JSON.stringify(slow));
      pass('every input acknowledged on the page within 50 ms (' + inputs.map((m) => m.detail.input + ' ' + m.detail.ms).join(', ') + ')');

      await page.locator('#thumb').scrollIntoViewIfNeeded();
      await page.waitForFunction(() => { const i = document.getElementById('thumb'); return i.complete && i.naturalWidth > 0; }, null, {timeout: 5000});
      assert.equal(await page.evaluate(() => document.getElementById('thumb').width), 160, 'the thumbnail is drawn 160 wide');
      const position = await page.evaluate(() => getComputedStyle(document.getElementById('frame-5')).backgroundPosition);
      assert.equal(position, '-80px -45px', 'sprite frame 5 is column 1 of row 1');
      pass('the image node and sprite frames');

      // a page without the video stops its player
      await page.click('button[aria-label="Play or pause"]');
      await waitLocal(page, 'player_state', 'Playing');
      await page.evaluate(() => { window.__sameDocument = true; });
      await page.click('text=About');
      await page.waitForFunction(() => !document.querySelector('video'), null, {timeout: 10000});
      assert.equal(await page.evaluate(() => window.__sameDocument), true, 'View.nav kept the document');
      let fetched = 0;
      page.on('request', (r) => { if (r.url().includes('/o/')) fetched++; });
      await page.waitForTimeout(1200);
      assert.equal(fetched, 0, 'no fetches once the video left the page');
      assert.deepEqual(errors, [], 'no page errors');
      await context.close();
      pass('a page without the video (View.nav to /about) stopped its player');
    }

    // ---- the progressive file, as a browser without MSE or HLS plays it ----
    {
      const {context, page, errors, go} = await open(browser, url + '/?media-engine=progressive');
      await go();
      await page.waitForSelector('video[data-media]:not([controls])');
      await page.click('button[aria-label="Play"]');
      await waitLocal(page, 'player_state', 'Playing');
      const first = named(await marks(page), 'media:first-frame');
      assert.equal(first.length === 1 && first[0].detail.engine, 'progressive', 'the progressive engine played');
      assert.ok((await page.evaluate(() => document.querySelector('video').currentSrc)).endsWith('/o/' + index.progressive), 'the element plays the file');
      await page.focus('[data-media-screen]');
      await page.keyboard.press('ArrowRight');
      await page.waitForFunction(() => performance.getEntriesByName('media:seek-playing').length >= 1, null, {timeout: 10000});
      assert.deepEqual(errors, [], 'no page errors');
      await context.close();
      pass('the progressive engine (?media-engine=progressive): first frame in ' + first[0].detail.ms + ' ms, and a seek played on (a Range request)');
    }

    // ---- integrity: a segment that does not hash to its name ----
    {
      const {context, page, errors, go} = await open(browser, url);
      const tampered = segments.s0[0];
      await page.route('**/o/' + tampered, async (route) => {
        const response = await route.fetch();
        const body = Buffer.from(await response.body());
        body[body.length - 1] ^= 1;
        await route.fulfill({response, body});
      });
      await go();
      await page.waitForSelector('video[data-media]:not([controls])');
      await page.click('button[aria-label="Play"]');
      await waitLocal(page, 'player_state', 'Error');
      assert.equal(await local(page, 'player_error'), 'integrity');
      assert.ok(await page.locator('text=does not hash to its name').isVisible(), 'the error says why');
      assert.ok(named(await marks(page), 'media:error').some((m) => m.detail.kind === 'integrity'), 'an error mark');
      await heard(page, 'film: Error');
      await page.unroute('**/o/' + tampered);
      await page.click('text=Try again');
      await waitLocal(page, 'player_state', 'Playing');
      assert.deepEqual(errors.filter((e) => !e.includes('does not hash')), [], 'no other page errors');
      await context.close();
      pass('a segment that does not hash to its name stopped playback with an integrity error; Retry played');
    }

    // ---- the socket drops ----
    {
      const {context, page, go} = await open(browser, url);
      let refuse = false;
      const sockets = [];
      await page.routeWebSocket(/.*/, (ws) => {
        if (refuse) { ws.close({code: 4001, reason: 'offline'}); return; }
        ws.connectToServer();
        sockets.push(ws);
      });
      await go();
      await page.waitForSelector('video[data-media]:not([controls])');
      await page.click('button[aria-label="Play"]');
      await waitLocal(page, 'player_state', 'Playing');
      await heard(page, 'film: Playing');
      refuse = true;
      for (const ws of sockets.splice(0)) await ws.close({code: 4000, reason: 'dropped'});
      await page.waitForFunction(() => window.__link.includes('down'), null, {timeout: 5000});
      const t0 = await page.evaluate(() => document.querySelector('video').currentTime);
      await page.waitForTimeout(2500);
      const t1 = await page.evaluate(() => document.querySelector('video').currentTime);
      assert.ok(t1 - t0 > 1.5, 'playback went on without the socket: ' + t0 + ' -> ' + t1);
      await page.focus('[data-media-screen]');
      await page.keyboard.press('k');
      await waitLocal(page, 'player_state', 'Paused');
      assert.ok(!(await page.evaluate(() => document.body.innerText.includes('film: Paused'))), 'the session could not hear it yet');
      refuse = false;
      await heard(page, 'film: Paused', 20000);
      assert.equal(await page.evaluate(() => window.__link[window.__link.length - 1]), 'up', 'std/livejs reconnected');
      await context.close();
      pass('playback went on ' + (t1 - t0).toFixed(1) + ' s without the socket; the session heard Paused once it was back');
    }

    // ---- reports ----
    {
      const {context, page, go} = await open(browser, url);
      await go();
      await page.waitForSelector('video[data-media]:not([controls])');
      await page.click('button[aria-label="Play"]');
      await waitLocal(page, 'player_state', 'Playing');
      await page.goto(url + '/about');
      await page.waitForTimeout(800);
      assert.equal(await (await fetch(url + '/media/reports')).text(), '', 'no report without consent');
      await go();
      await page.waitForSelector('video[data-media]:not([controls])');
      await page.click('text=Share anonymous playback reports');
      await waitLocal(page, 'share', 'true');
      await page.click('button[aria-label="Play"]');
      await waitLocal(page, 'player_state', 'Playing');
      await page.waitForTimeout(1000);
      const tall = await page.evaluate(() => document.querySelector('video').clientHeight * devicePixelRatio);
      if (tall < 360) assert.equal(await local(page, 'player_rendition'), '180p', 'the video is ' + tall + ' device pixels tall: the ABR keeps 180p');
      await page.goto('about:blank');
      let text = '';
      for (let i = 0; i < 50 && !text; i++) {
        text = await (await fetch(url + '/media/reports')).text();
        if (!text) await new Promise((r) => setTimeout(r, 100));
      }
      const lines = text.trim().split('\n').filter(Boolean);
      assert.equal(lines.length, 1, 'one report: ' + text.slice(0, 300));
      const report = JSON.parse(lines[0]);
      assert.equal(report.v, 1);
      const names = report.events.map((e) => e.name);
      for (const want of ['media:first-frame', 'media:input']) assert.ok(names.includes(want), 'the report has ' + want + ': ' + names.join(' '));
      assert.ok(!names.includes('media:transition'), 'transitions stay in the page');
      const allowed = new Set(['name', 'ms', 'engine', 'input', 'from', 'to', 'kind']);
      for (const e of report.events) for (const k of Object.keys(e)) assert.ok(allowed.has(k), 'an event names only what it measured: ' + JSON.stringify(e));
      assert.ok(!lines[0].includes('film') && !lines[0].includes('127.0.0.1'), 'the report names no video and no address');
      await context.close();
      pass('reports: none without consent; with it, ' + report.events.length + ' events sent as the page hid, naming nothing (and at 1x the ABR kept 180p)');
    }
  } finally {
    if (browser) await browser.close();
    server.kill();
  }
})().catch((e) => { console.error('FAIL ' + (e && e.stack || e)); process.exitCode = 1; });
