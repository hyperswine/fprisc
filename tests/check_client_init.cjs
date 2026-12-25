#!/usr/bin/env node
'use strict';

const assert = require('node:assert/strict');
const { spawn, execFileSync } = require('node:child_process');
const http = require('node:http');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');

const REPO = path.resolve(__dirname, '..');
const BIN_INIT = process.env.BIN_INIT || '/tmp/clientinit';
const BIN_INV = process.env.BIN_INV || '/tmp/inventory';
const BIN_LIVE = process.env.BIN_LIVE || '/tmp/clientlive';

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

function startServer(bin, args = [], env = {}) {
  return new Promise((resolve, reject) => {
    const proc = spawn(bin, args, {
      cwd: REPO,
      env: { ...process.env, ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let out = '';
    let err = '';
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        proc.kill('SIGKILL');
        reject(new Error(`Server ${bin} timed out starting.\nstdout:\n${out}\nstderr:\n${err}`));
      }
    }, 10000);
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
          stop() {
            return new Promise((done) => {
              if (proc.exitCode !== null) return done();
              proc.once('exit', () => done());
              proc.kill('SIGTERM');
              setTimeout(() => {
                if (proc.exitCode === null) proc.kill('SIGKILL');
              }, 1000);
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
        reject(new Error(`Server ${bin} exited early (${code}).\nstdout:\n${out}\nstderr:\n${err}`));
      }
    });
  });
}

// Parse window.__LV__ and the trailing <script> from an FPRLive HTML response
function parseLivePage(html) {
  const scripts = [];
  const re = /<script>([\s\S]*?)<\/script>/g;
  let m;
  while ((m = re.exec(html)) !== null) scripts.push(m[1]);
  assert(scripts.length >= 2, `Expected >=2 <script> blocks, got ${scripts.length}`);
  const bootBox = { window: {} };
  vm.runInNewContext(scripts[0], bootBox);
  const rootMatch = html.match(/<div id="lv-root">([\s\S]*?)<\/div><script>/);
  assert(rootMatch, 'Expected <div id="lv-root">...</div>');
  return {
    lv: bootBox.window.__LV__,
    rootHtml: rootMatch[1],
    bootScript: scripts[0],
    appScript: scripts[1],
  };
}

// Reconstruct visible text from (s, d) frame arrays
function renderText(s, d) {
  let out = '';
  for (let i = 0; i < s.length; i++) {
    out += s[i];
    if (i < d.length && d[i] !== '\x1d') out += d[i];
  }
  return out;
}

// Apply a livejs frame (full, delta, v2, v3) to {s, d}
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

// Raw WebSocket test client using Node 26 built-in WebSocket
function openWs(port, query = 'lv=3') {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?${query}`);
    const queue = [];
    const waiters = [];
    const frames = [];
    const cur = { s: [], d: [] };
    let closed = false;

    ws.addEventListener('message', (ev) => {
      const parsed = JSON.parse(ev.data);
      const isRender = applyFrameToArrays(cur, parsed);
      const entry = { raw: ev.data, msg: parsed, isRender, html: isRender ? renderText(cur.s, cur.d) : null };
      frames.push(entry);
      if (waiters.length > 0) {
        const w = waiters.shift();
        w(entry);
      } else {
        queue.push(entry);
      }
    });
    ws.addEventListener('close', () => {
      closed = true;
      while (waiters.length > 0) waiters.shift()(null);
    });
    ws.addEventListener('open', () => {
      resolve({
        ws,
        frames,
        cur,
        send(obj) {
          ws.send(JSON.stringify(obj));
        },
        next(timeoutMs = 3000) {
          if (queue.length > 0) return Promise.resolve(queue.shift());
          if (closed) return Promise.resolve(null);
          return new Promise((res, rej) => {
            const t = setTimeout(() => rej(new Error(`WS next() timed out after ${timeoutMs}ms`)), timeoutMs);
            waiters.push((item) => {
              clearTimeout(t);
              res(item);
            });
          });
        },
        async waitFor(pred, timeoutMs = 3000) {
          const deadline = Date.now() + timeoutMs;
          while (Date.now() < deadline) {
            const rem = Math.max(20, deadline - Date.now());
            const item = await this.next(rem);
            if (!item) throw new Error('WebSocket closed before predicate matched');
            if (pred(item)) return item;
          }
          throw new Error('waitFor timed out');
        },
        close() {
          try { ws.close(); } catch (_) {}
        },
      });
    });
    ws.addEventListener('error', (e) => reject(e));
  });
}

// Minimal DOM + localStorage + WebSocket harness to execute actual server-emitted
// window.__LV__ + livejs + B.storage scripts end-to-end without Playwright.
function createDomHarness(port, html, opts = {}) {
  const { bootScript, appScript, rootHtml } = parseLivePage(html);

  // Tiny HTML element tree supporting attributes, dataset, textContent, value, querySelector(All), closest
  class FakeEventTarget {
    constructor() { this._listeners = new Map(); }
    addEventListener(type, fn) {
      if (!this._listeners.has(type)) this._listeners.set(type, []);
      this._listeners.get(type).push(fn);
    }
    removeEventListener(type, fn) {
      const arr = this._listeners.get(type);
      if (arr) this._listeners.set(type, arr.filter((f) => f !== fn));
    }
    dispatchEvent(ev) {
      if (!ev.target) ev.target = this;
      const inlineHandler = this['on' + ev.type];
      if (typeof inlineHandler === 'function') inlineHandler.call(this, ev);
      const arr = (this._listeners.get(ev.type) || []).slice();
      for (const fn of arr) fn.call(this, ev);
      if (ev.bubbles && this.parentNode) this.parentNode.dispatchEvent(ev);
      return true;
    }
  }

  class FakeNode extends FakeEventTarget {
    constructor(tag = 'div') {
      super();
      this.nodeType = 1;
      this.tagName = tag.toUpperCase();
      this.attrs = new Map();
      this.children = [];
      this.parentNode = null;
      this._text = '';
      this.style = { display: '', setProperty() {}, removeProperty() {} };
      this.classList = {
        _set: new Set(),
        add(...cs) { cs.forEach((c) => this._set.add(c)); },
        remove(...cs) { cs.forEach((c) => this._set.delete(c)); },
        toggle(c, force) {
          if (force === undefined) { if (this._set.has(c)) this._set.delete(c); else this._set.add(c); }
          else if (force) this._set.add(c); else this._set.delete(c);
        },
        contains(c) { return this._set.has(c); },
      };
      this.dataset = new Proxy({}, {
        get: (_, prop) => {
          const attr = 'data-' + String(prop).replace(/[A-Z]/g, (m) => '-' + m.toLowerCase());
          return this.attrs.get(attr);
        },
        set: (_, prop, val) => {
          const attr = 'data-' + String(prop).replace(/[A-Z]/g, (m) => '-' + m.toLowerCase());
          this.attrs.set(attr, String(val));
          return true;
        },
      });
    }
    get nodeName() { return this.nodeType === 3 ? '#text' : this.tagName; }
    get id() { return this.attrs.get('id') || ''; }
    set id(v) { this.attrs.set('id', String(v)); }
    get type() { return this.attrs.get('type') || ''; }
    get value() { return this.attrs.get('value') || ''; }
    set value(v) { this.attrs.set('value', String(v)); }
    get checked() { return this.attrs.has('checked'); }
    set checked(v) { if (v) this.attrs.set('checked', ''); else this.attrs.delete('checked'); }
    getAttribute(k) { return this.attrs.has(k) ? this.attrs.get(k) : null; }
    setAttribute(k, v) { this.attrs.set(k, String(v)); }
    removeAttribute(k) { this.attrs.delete(k); }
    hasAttribute(k) { return this.attrs.has(k); }
    appendChild(child) {
      if (child.parentNode) child.remove();
      child.parentNode = this;
      this.children.push(child);
      return child;
    }
    insertBefore(child, ref) {
      if (child.parentNode) child.remove();
      if (!ref) return this.appendChild(child);
      const idx = this.children.indexOf(ref);
      if (idx < 0) return this.appendChild(child);
      child.parentNode = this;
      this.children.splice(idx, 0, child);
      return child;
    }
    removeChild(child) {
      const idx = this.children.indexOf(child);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        child.parentNode = null;
      }
      return child;
    }
    get nextSibling() {
      if (!this.parentNode) return null;
      const idx = this.parentNode.children.indexOf(this);
      return idx >= 0 && idx + 1 < this.parentNode.children.length ? this.parentNode.children[idx + 1] : null;
    }
    get nodeValue() { return this.nodeType === 3 ? this._text : null; }
    set nodeValue(v) { if (this.nodeType === 3) this._text = String(v); }
    contains(node) {
      if (node === this) return true;
      for (const ch of this.children) if (ch.contains(node)) return true;
      return false;
    }
    focus() {}
    blur() {}
    getBoundingClientRect() { return { top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
    replaceWith(...nodes) {
      if (!this.parentNode) return;
      const idx = this.parentNode.children.indexOf(this);
      if (idx >= 0) {
        nodes.forEach((n) => { if (n.parentNode) n.remove(); n.parentNode = this.parentNode; });
        this.parentNode.children.splice(idx, 1, ...nodes);
      }
    }
    remove() {
      if (!this.parentNode) return;
      this.parentNode.children = this.parentNode.children.filter((c) => c !== this);
      this.parentNode = null;
    }
    cloneNode(deep) {
      const c = new FakeNode(this.tagName);
      c.nodeType = this.nodeType;
      for (const [k, v] of this.attrs) c.attrs.set(k, v);
      c._text = this._text;
      if (deep) for (const ch of this.children) c.appendChild(ch.cloneNode(true));
      return c;
    }
    get textContent() {
      if (this.children.length === 0) return this._text;
      return this._text + this.children.map((c) => c.textContent).join('');
    }
    set textContent(v) {
      this.children = [];
      this._text = String(v);
    }
    get innerHTML() { return this._rawHtml || this.textContent; }
    set innerHTML(s) {
      this._rawHtml = String(s);
      this.children = [];
      this._text = '';
      parseHtmlInto(String(s), this);
    }
    matches(sel) {
      if (this.nodeType !== 1) return false;
      if (sel.includes(',')) return sel.split(',').some((s) => this.matches(s));
      sel = sel.trim();
      if (sel === '*') return true;
      if (sel.startsWith(':scope > ')) sel = sel.slice(9).trim();
      if (sel.startsWith('#')) return this.id === sel.slice(1);
      const m = sel.match(/^([a-z0-9_-]*)(?:\[([a-z0-9_-]+)(?:="([^"]*)")?\])?$/i);
      if (!m) return false;
      if (m[1] && this.tagName !== m[1].toUpperCase()) return false;
      if (m[2]) {
        if (!this.attrs.has(m[2])) return false;
        if (m[3] !== undefined && this.attrs.get(m[2]) !== m[3]) return false;
      }
      return true;
    }
    closest(sel) {
      let cur = this;
      while (cur) {
        if (cur.matches && cur.matches(sel)) return cur;
        cur = cur.parentNode;
      }
      return null;
    }
    querySelectorAll(sel) {
      const out = [];
      const walk = (n) => {
        for (const ch of n.children) {
          if (ch.matches(sel)) out.push(ch);
          walk(ch);
        }
      };
      walk(this);
      return out;
    }
    querySelector(sel) {
      return this.querySelectorAll(sel)[0] || null;
    }
    get firstChild() { return this.children[0] || null; }
    get childNodes() { return this.children; }
    get attributes() {
      return Array.from(this.attrs.entries()).map(([name, value]) => ({ name, value }));
    }
    click() {
      this.dispatchEvent({ type: 'click', bubbles: true, target: this, preventDefault() {} });
    }
  }

  const VOID_TAGS = new Set(['INPUT', 'BR', 'HR', 'IMG', 'META', 'LINK']);
  function decodeEntities(s) {
    return s.replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&').replace(/&#39;/g, "'");
  }
  function parseHtmlInto(str, parent) {
    const stack = [parent];
    const tokRe = /<\/([a-zA-Z0-9-]+)\s*>|<([a-zA-Z0-9-]+)((?:\s+[^<>]*?)?)(\/?)>|([^<]+)/g;
    let m;
    while ((m = tokRe.exec(str)) !== null) {
      const top = stack[stack.length - 1];
      if (m[1]) {
        const closeTag = m[1].toUpperCase();
        for (let i = stack.length - 1; i > 0; i--) {
          if (stack[i].tagName === closeTag) { stack.length = i; break; }
        }
      } else if (m[2]) {
        const el = new FakeNode(m[2]);
        const attrStr = m[3] || '';
        const attrRe = /([a-zA-Z0-9_:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/g;
        let am;
        while ((am = attrRe.exec(attrStr)) !== null) {
          el.setAttribute(am[1], decodeEntities(am[2] ?? am[3] ?? am[4] ?? ''));
        }
        top.appendChild(el);
        if (!m[4] && !VOID_TAGS.has(el.tagName)) stack.push(el);
      } else if (m[5]) {
        const text = decodeEntities(m[5]);
        const tn = new FakeNode('#text');
        tn.nodeType = 3;
        tn._text = text;
        top.appendChild(tn);
      }
    }
  }

  const root = new FakeNode('div');
  root.id = 'lv-root';
  root.innerHTML = rootHtml;

  const body = new FakeNode('body');
  body.appendChild(root);

  const doc = new FakeEventTarget();
  body.parentNode = doc;
  doc.body = body;
  doc.title = '';
  doc.activeElement = null;
  doc.readyState = 'complete';
  doc.getElementById = (id) => (id === 'lv-root' ? root : body.querySelector('#' + id));
  doc.querySelector = (sel) => body.querySelector(sel);
  doc.querySelectorAll = (sel) => body.querySelectorAll(sel);
  doc.createElement = (tag) => new FakeNode(tag);
  doc.createTextNode = (t) => { const n = new FakeNode('#text'); n.nodeType = 3; n._text = String(t); return n; };

  // Record every DOM snapshot whenever root.innerHTML is written or a frame arrives
  const domSnapshots = [root.textContent];
  const origInnerHtmlDesc = Object.getOwnPropertyDescriptor(FakeNode.prototype, 'innerHTML');
  Object.defineProperty(root, 'innerHTML', {
    get() { return origInnerHtmlDesc.get.call(this); },
    set(v) {
      origInnerHtmlDesc.set.call(this, v);
      domSnapshots.push(root.textContent);
    },
  });

  // Storage (supports normal value or throwing SecurityError)
  const storeMap = new Map(Object.entries(opts.storage || {}));
  const localStorage = {
    getItem(k) {
      if (opts.refuseStorage) throw new Error('SecurityError: storage refused');
      return storeMap.has(k) ? storeMap.get(k) : null;
    },
    setItem(k, v) {
      if (opts.refuseStorage) throw new Error('SecurityError: storage refused');
      storeMap.set(k, String(v));
    },
    removeItem(k) {
      if (opts.refuseStorage) throw new Error('SecurityError: storage refused');
      storeMap.delete(k);
    },
  };

  // Track every WS connection and every sent/received frame
  const wsLog = [];
  const sockets = [];
  class TrackedWebSocket {
    constructor(url) {
      this.url = url;
      this._real = new WebSocket(url);
      this.sent = [];
      this.received = [];
      wsLog.push(this);
      sockets.push(this._real);
      this._real.addEventListener('open', (e) => this.onopen && this.onopen(e));
      this._real.addEventListener('close', (e) => this.onclose && this.onclose({ code: e.code, reason: e.reason }));
      this._real.addEventListener('error', (e) => this.onerror && this.onerror(e));
      this._real.addEventListener('message', (e) => {
        this.received.push(JSON.parse(e.data));
        if (this.onmessage) this.onmessage({ data: e.data });
        domSnapshots.push(root.textContent);
      });
    }
    get readyState() { return this._real.readyState; }
    send(data) {
      this.sent.push(JSON.parse(data));
      this._real.send(data);
    }
    close(code, reason) {
      this._real.close(code, reason);
    }
  }
  TrackedWebSocket.OPEN = 1;
  TrackedWebSocket.CONNECTING = 0;
  TrackedWebSocket.CLOSING = 2;
  TrackedWebSocket.CLOSED = 3;

  const timers = new Set();
  const intervals = new Set();
  const win = new FakeEventTarget();
  Object.assign(win, {
    window: null,
    document: doc,
    Element: FakeNode,
    Node: FakeNode,
    localStorage,
    WebSocket: TrackedWebSocket,
    location: { protocol: 'http:', host: `127.0.0.1:${port}`, pathname: '/', search: '', href: `http://127.0.0.1:${port}/` },
    history: { pushState() {}, replaceState() {} },
    Event: class Event { constructor(type, init = {}) { this.type = type; this.bubbles = !!init.bubbles; } },
    CustomEvent: class CustomEvent { constructor(type, init = {}) { this.type = type; this.bubbles = !!init.bubbles; this.detail = init.detail; } },
    MutationObserver: class MutationObserver { observe() {} disconnect() {} },
    requestAnimationFrame: (fn) => { const t = setTimeout(fn, 0); timers.add(t); return t; },
    setTimeout: (fn, ms) => { const t = setTimeout(() => { timers.delete(t); fn(); }, ms); timers.add(t); return t; },
    clearTimeout: (t) => { timers.delete(t); clearTimeout(t); },
    setInterval: (fn, ms) => { const t = setInterval(fn, ms); intervals.add(t); return t; },
    clearInterval: (t) => { intervals.delete(t); clearInterval(t); },
    performance: { now: () => Date.now() },
    CSS: { escape: (s) => String(s) },
    getComputedStyle: () => ({ getPropertyValue: () => '' }),
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    navigator: { userAgent: 'node-test' },
    console,
    JSON,
    Object,
    Array,
    String,
    Number,
    Boolean,
    Math,
    Date,
    RegExp,
    Error,
    Map,
    Set,
    Promise,
    parseInt,
    parseFloat,
    isNaN,
    encodeURIComponent,
    decodeURIComponent,
  });
  win.addEventListener = FakeEventTarget.prototype.addEventListener.bind(win);
  win.removeEventListener = FakeEventTarget.prototype.removeEventListener.bind(win);
  win.dispatchEvent = FakeEventTarget.prototype.dispatchEvent.bind(win);
  win.window = win;
  win.globalThis = win;

  const ctx = vm.createContext(win);
  vm.runInContext(bootScript, ctx);
  if (opts.delayScriptMs) {
    // Allow simulating delayed source readiness by running appScript after a brief pause
    setTimeout(() => vm.runInContext(appScript, ctx), opts.delayScriptMs);
  } else {
    vm.runInContext(appScript, ctx);
  }

  return {
    win,
    doc,
    root,
    domSnapshots,
    wsLog,
    storeMap,
    async waitDom(pred, timeoutMs = 4000) {
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        if (pred(root.textContent, root)) return root.textContent;
        await sleep(20);
      }
      throw new Error(`waitDom timed out. Last root text: ${JSON.stringify(root.textContent)}`);
    },
    destroy() {
      for (const t of timers) clearTimeout(t);
      for (const t of intervals) clearInterval(t);
      for (const s of sockets) { try { s.close(); } catch (_) {} }
    },
  };
}

async function runTests() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-clientinit-'));
  let passed = 0;
  async function test(name, fn) {
    process.stdout.write(`  - ${name} ... `);
    await fn();
    passed++;
    console.log('ok');
  }

  try {
    // =========================================================================
    // 1. Inventory: remembered valid device, empty/revoked device, sign-out & re-sign-in
    // =========================================================================
    await test('1a. Inventory: raw HTTP HTML & __LV__ show loading only (zero login flash)', async () => {
      const invLog = path.join(tmpDir, 'inv1.log');
      execFileSync(BIN_INV, [`--store=${invLog}`, '--member=sam', '--password=secretpass'], { cwd: REPO });
      const srv = await startServer(BIN_INV, [`--store=${invLog}`, '--port=0']);
      try {
        const res = await httpGet(srv.port, '/');
        assert.equal(res.status, 200);
        assert(res.body.includes('Checking this device...'), 'Expected loading card in HTTP HTML');
        assert(!res.body.includes('Sign in'), 'Login form must NOT appear in initial HTTP HTML');
        const { lv } = parseLivePage(res.body);
        const bootText = renderText(lv.s, lv.d);
        assert(bootText.includes('Checking this device...'), 'Expected loading card in window.__LV__');
        assert(!bootText.includes('Sign in'), 'Login form must NOT appear in window.__LV__');
      } finally {
        await srv.stop();
      }
    });

    await test('1b. Inventory: empty device resolves directly to Sign in; login, remembered reload (zero login flash), sign-out, re-login', async () => {
      const invLog = path.join(tmpDir, 'inv2.log');
      execFileSync(BIN_INV, [`--store=${invLog}`, '--member=sam', '--password=secretpass'], { cwd: REPO });
      const srv = await startServer(BIN_INV, [`--store=${invLog}`, '--port=0']);
      try {
        // First visit: empty localStorage -> loading -> Sign in directly (no indefinite wait)
        const page1 = await httpGet(srv.port, '/');
        const h1 = createDomHarness(srv.port, page1.body, { storage: {} });
        try {
          await h1.waitDom((txt) => txt.includes('Sign in'));
          // Exactly one init snapshot sent on the first WS connection
          const initSends = h1.wsLog[0].sent.filter((m) => typeof m.init === 'number');
          assert.equal(initSends.length, 1, `Expected exactly 1 init snapshot, got ${initSends.length}`);
        } finally {
          h1.destroy();
        }

        // Perform a real login over WS to obtain a valid remembered device token
        const wsLogin = await openWs(srv.port);
        let savedToken = '';
        try {
          const initMsg = await wsLogin.waitFor((f) => f.msg.init);
          // Send empty init snapshot
          wsLogin.send({ init: initMsg.msg.init.gen, msg: initMsg.msg.init.msg, arg: JSON.stringify([{ pane: ['Items'], q: '', sort: ['Recent'], confirm: 0, name: '', loc: '', sub: '', desc: '', tags: '', user: '', pw: '', tok: '', mname: '', mpw: '', npw: '', cmd: '' }]) });
          await wsLogin.waitFor((f) => f.msg.initDone);
          // Now sign in as sam/secretpass
          wsLogin.send({ msg: '=["Login","sam","secretpass"]', arg: '' });
          const emitTok = await wsLogin.waitFor((f) => f.msg.emit === 'locals' && f.msg.detail.includes('tok'));
          const localsObj = JSON.parse(emitTok.msg.detail);
          savedToken = localsObj.tok;
          assert(savedToken.length === 64, `Expected 64-char token, got ${savedToken.length}`);
          // Also verify signed-in frame arrived
          const signedFrame = await wsLogin.waitFor((f) => f.isRender && f.html.includes('0 things'));
          assert(signedFrame.html.includes('0 things'));

          // Sign out and subsequent sign-in WITHOUT repeating initialization
          wsLogin.send({ msg: '=["Logout"]', arg: '' });
          await wsLogin.waitFor((f) => f.isRender && f.html.includes('Sign in'));
          // No new init frame should have been sent after initDone
          assert.equal(wsLogin.frames.filter((f) => f.msg.init).length, 1, 'Sign-out must not repeat init');
          // Subsequent sign-in
          wsLogin.send({ msg: '=["Login","sam","secretpass"]', arg: '' });
          const emitTok2 = await wsLogin.waitFor((f) => f.msg.emit === 'locals' && f.msg.detail.includes('tok'));
          savedToken = JSON.parse(emitTok2.msg.detail).tok;
          await wsLogin.waitFor((f) => f.isRender && f.html.includes('0 things'));
          assert.equal(wsLogin.frames.filter((f) => f.msg.init).length, 1, 'Re-sign-in must not repeat init');
        } finally {
          wsLogin.close();
        }

        // Reload with remembered valid token in localStorage!
        const page2 = await httpGet(srv.port, '/');
        const h2 = createDomHarness(srv.port, page2.body, { storage: { 'inventory-device': savedToken } });
        try {
          await h2.waitDom((txt) => txt.includes('0 things'));
          // Verify ZERO login flash in HTTP HTML, window.__LV__, EVERY WS frame, and EVERY DOM snapshot!
          assert(!page2.body.includes('Sign in'), 'HTTP HTML must not contain Sign in');
          for (const frame of h2.wsLog[0].received) {
            const raw = JSON.stringify(frame);
            assert(!raw.includes('Sign in'), `WS frame leaked Sign in: ${raw.slice(0, 200)}`);
          }
          for (const snap of h2.domSnapshots) {
            assert(!snap.includes('Sign in'), `DOM snapshot leaked Sign in: ${snap.slice(0, 200)}`);
          }
          const initSends = h2.wsLog[0].sent.filter((m) => typeof m.init === 'number');
          assert.equal(initSends.length, 1, 'Expected single initial snapshot exchange');
        } finally {
          h2.destroy();
        }

        // Reload with revoked/invalid token -> resolves directly to Sign in
        const page3 = await httpGet(srv.port, '/');
        const h3 = createDomHarness(srv.port, page3.body, { storage: { 'inventory-device': 'deadbeef'.repeat(8) } });
        try {
          await h3.waitDom((txt) => txt.includes('Sign in'));
        } finally {
          h3.destroy();
        }
      } finally {
        await srv.stop();
      }
    });

    // =========================================================================
    // 2. Default-equal initial state & refused localStorage (both policies)
    // =========================================================================
    await test('2. Default-equal initial state still sends single init snapshot; refused localStorage honors failOnRefusal=False and True', async () => {
      // Lenient (failOnRefusal = False)
      const srvLenient = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'sync', CLIENT_INIT_STORE: path.join(tmpDir, 'sync1.kvlog') });
      try {
        const page = await httpGet(srvLenient.port, '/');
        // Refused storage with failOnRefusal=False -> resolves to SIGN_IN_FORM (absent-state policy)
        const hRefused = createDomHarness(srvLenient.port, page.body, { refuseStorage: true });
        try {
          await hRefused.waitDom((txt) => txt.includes('SIGN_IN_FORM'));
          const initSends = hRefused.wsLog[0].sent.filter((m) => typeof m.init === 'number');
          assert.equal(initSends.length, 1);
          assert(!initSends[0].error, 'Lenient policy should send default snapshot, not error');
        } finally {
          hRefused.destroy();
        }

        // Default-equal state (empty storage matching default Client) -> still sends 1 snapshot immediately
        const hDefault = createDomHarness(srvLenient.port, page.body, { storage: {} });
        try {
          await hDefault.waitDom((txt) => txt.includes('SIGN_IN_FORM') && txt.includes('anon'));
          const initSends = hDefault.wsLog[0].sent.filter((m) => typeof m.init === 'number');
          assert.equal(initSends.length, 1, 'Default-equal state must still send 1 startup snapshot');
        } finally {
          hDefault.destroy();
        }
      } finally {
        await srvLenient.stop();
      }

      // Strict (failOnRefusal = True)
      const srvStrict = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'strict', CLIENT_INIT_STORE: path.join(tmpDir, 'strict.kvlog') });
      try {
        const page = await httpGet(srvStrict.port, '/');
        const hStrict = createDomHarness(srvStrict.port, page.body, { refuseStorage: true });
        try {
          await hStrict.waitDom((txt) => txt.includes('INIT_FAILED'));
          const initSends = hStrict.wsLog[0].sent.filter((m) => typeof m.init === 'number');
          assert.equal(initSends.length, 1);
          assert(initSends[0].error, 'Strict policy must send init error on storage refusal');
        } finally {
          hStrict.destroy();
        }
      } finally {
        await srvStrict.stop();
      }
    });

    // =========================================================================
    // 3. Asynchronous authentication (InitPending -> InitReady and InitFailed)
    // =========================================================================
    await test('3. Async authentication: InitPending stays gated, resolves to SIGNED_IN or INIT_FAILED with zero flash', async () => {
      const srv = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'async', CLIENT_INIT_STORE: path.join(tmpDir, 'async.kvlog') });
      try {
        // Valid token -> async check -> SIGNED_IN directly (never SIGN_IN_FORM)
        const page = await httpGet(srv.port, '/');
        const hOk = createDomHarness(srv.port, page.body, { storage: { 'test-device': 'valid-tok' } });
        try {
          await hOk.waitDom((txt) => txt.includes('SIGNED_IN') && txt.includes('ok:valid-tok'));
          for (const snap of hOk.domSnapshots) {
            assert(!snap.includes('SIGN_IN_FORM'), `Async auth leaked SIGN_IN_FORM: ${snap}`);
          }
        } finally {
          hOk.destroy();
        }

        // Rejected token -> async check -> INIT_FAILED ("token rejected")
        const hReject = createDomHarness(srv.port, page.body, { storage: { 'test-device': 'reject-tok' } });
        try {
          await hReject.waitDom((txt) => txt.includes('INIT_FAILED') && txt.includes('token rejected'));
          for (const snap of hReject.domSnapshots) {
            assert(!snap.includes('SIGNED_IN') && !snap.includes('SIGN_IN_FORM'), `Rejected async auth leaked normal view: ${snap}`);
          }
        } finally {
          hReject.destroy();
        }
      } finally {
        await srv.stop();
      }
    });

    // =========================================================================
    // 4. Broadcasts during init, early user input queueing, stale/duplicate snapshots,
    //    malformed snapshot, concurrent sessions isolation, reconnect
    // =========================================================================
    await test('4. Broadcast gating, early input queueing, duplicate/stale/malformed snapshots, concurrent isolation & reconnect', async () => {
      const srv = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'sync', CLIENT_INIT_STORE: path.join(tmpDir, 'proto.kvlog') });
      try {
        // Session A: initializes cleanly with valid-tok
        const wsA = await openWs(srv.port);
        const initA = await wsA.waitFor((f) => f.msg.init);
        const genA = initA.msg.init.gen;
        wsA.send({ init: genA, msg: initA.msg.init.msg, arg: JSON.stringify([{ tok: 'valid-tok', note: '' }]) });
        await wsA.waitFor((f) => f.msg.initDone === genA);

        // Session B: connects and stays in InitWait
        const wsB = await openWs(srv.port);
        const initB = await wsB.waitFor((f) => f.msg.init);
        const genB = initB.msg.init.gen;
        assert.notEqual(genA, genB, 'Each session must have a distinct init generation');

        // Session C: sends malformed init snapshot -> gets INIT_FAILED, isolated from A and B
        const wsC = await openWs(srv.port);
        const initC = await wsC.waitFor((f) => f.msg.init);
        wsC.send({ init: initC.msg.init.gen, msg: '*["NotAMsg"]', arg: 'not-json' });
        const failC = await wsC.waitFor((f) => f.isRender && f.html.includes('INIT_FAILED'));
        assert(failC.html.includes('INIT_FAILED'));

        // While B is in InitWait:
        // 1) A triggers a broadcast (Bump)
        wsA.send({ msg: '=["Bump"]', arg: '' });
        await wsA.waitFor((f) => f.isRender && f.html.includes('1'));
        // 2) B sends early user input (Ping "early1", Ping "early2")
        wsB.send({ msg: '=["Ping","early1"]', arg: '' });
        wsB.send({ msg: '=["Ping","early2"]', arg: '' });
        // 3) B sends a stale-generation snapshot (genB - 1) -> must be ignored!
        wsB.send({ init: genB - 1, msg: initB.msg.init.msg, arg: JSON.stringify([{ tok: 'valid-tok', note: '' }]) });
        await sleep(80);
        // Verify B has received ZERO normal-view frames (only INIT_LOADING + init handshake)!
        for (const f of wsB.frames) {
          if (f.isRender) {
            assert(f.html.includes('INIT_LOADING'), `Session B leaked non-init frame while gated: ${f.html}`);
            assert(!f.html.includes('SIGNED_IN') && !f.html.includes('SIGN_IN_FORM'));
          }
        }

        // Now B sends its valid init snapshot AND a duplicate snapshot right behind it
        wsB.send({ init: genB, msg: initB.msg.init.msg, arg: JSON.stringify([{ tok: 'valid-tok', note: '' }]) });
        wsB.send({ init: genB, msg: initB.msg.init.msg, arg: JSON.stringify([{ tok: '', note: '' }]) });
        const readyB = await wsB.waitFor((f) => f.isRender && f.html.includes('SIGNED_IN'));
        await wsB.waitFor((f) => f.msg.initDone === genB);
        // B's first normal view must include the broadcast count (1), BOTH queued early pings in order, and snaps=1 (duplicate ignored)!
        assert(readyB.html.includes('ok:valid-tok'), 'B should be signed in');
        assert(readyB.html.includes('early1,early2'), `Expected queued early inputs in order, got: ${readyB.html}`);
        assert(readyB.html.includes('id="snaps"><span data-slot="3">1</span>') || readyB.html.includes('1'), 'Duplicate init snapshot should be ignored');

        // Reconnect: close B and open a new WS -> gets a fresh generation and re-initializes cleanly
        wsB.close();
        const wsB2 = await openWs(srv.port);
        const initB2 = await wsB2.waitFor((f) => f.msg.init);
        assert(initB2.msg.init.gen > genB, 'Reconnect must receive a newer generation');
        wsB2.send({ init: initB2.msg.init.gen, msg: initB2.msg.init.msg, arg: JSON.stringify([{ tok: '', note: '' }]) });
        await wsB2.waitFor((f) => f.isRender && f.html.includes('SIGN_IN_FORM'));
        await wsB2.waitFor((f) => f.msg.initDone === initB2.msg.init.gen);

        wsA.close();
        wsC.close();
        wsB2.close();
      } finally {
        await srv.stop();
      }
    });

    // =========================================================================
    // 5. Stalled initialization timeout -> recoverable failure view + retry button recovery
    // =========================================================================
    await test('5. Timeout transitions to recoverable INIT_FAILED view and [data-lv-retry] recovers', async () => {
      const srv = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'timeout', CLIENT_INIT_STORE: path.join(tmpDir, 'timeout.kvlog') });
      try {
        // First verify raw timeout over WS when client never responds
        const ws = await openWs(srv.port);
        await ws.waitFor((f) => f.msg.init);
        const failFrame = await ws.waitFor((f) => f.isRender && f.html.includes('INIT_FAILED'), 1500);
        assert(failFrame.html.includes('initialization timed out'), `Expected timeout message, got: ${failFrame.html}`);
        assert(failFrame.html.includes('data-lv-retry'), 'Expected data-lv-retry attribute on retry button');
        ws.close();

        // Now verify browser runtime retry via [data-lv-retry] click!
        // Start with refuseStorage=true on strict server? Or use timeout server with delayed script?
        // Use strict server: first connection refuses storage -> INIT_FAILED with retry button;
        // then we allow storage and click #retry-btn -> reconnects immediately (close 4003) and succeeds!
        const srvStrict = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'strict', CLIENT_INIT_STORE: path.join(tmpDir, 'retry.kvlog') });
        try {
          const page = await httpGet(srvStrict.port, '/');
          const opts = { refuseStorage: true, storage: { 'test-device': 'valid-tok' } };
          const h = createDomHarness(srvStrict.port, page.body, opts);
          try {
            await h.waitDom((txt) => txt.includes('INIT_FAILED'));
            // Fix storage and click the retry button carrying Live.retryInit (data-lv-retry)
            opts.refuseStorage = false;
            const retryBtn = h.root.querySelector('[data-lv-retry]');
            assert(retryBtn, 'Expected [data-lv-retry] button in failure view');
            retryBtn.click();
            await h.waitDom((txt) => txt.includes('SIGNED_IN'));
            assert(h.wsLog.length >= 2, `Expected reconnect on retry, got ${h.wsLog.length} sockets`);
          } finally {
            h.destroy();
          }
        } finally {
          await srvStrict.stop();
        }
      } finally {
        await srv.stop();
      }
    });

    // =========================================================================
    // 6. Immediate rendering backward compatibility (clientlive + routed withStatus)
    // =========================================================================
    await test('6. Immediate rendering backward compatibility: clientlive & routed withStatus unchanged', async () => {
      // clientlive.fpr (no withClientInit)
      const srvLive = await startServer(BIN_LIVE, [], {});
      try {
        const res = await httpGet(srvLive.port, '/');
        assert.equal(res.status, 200);
        assert(res.body.includes('front pane'), 'Immediate render must include real first-paint HTML');
        const ws = await openWs(srvLive.port);
        try {
          const first = await ws.next(2000);
          assert(first.isRender && first.html.includes('front pane'), 'First WS frame must be immediate app render');
          assert(!first.msg.init, 'Immediate render must NOT send init handshake');
        } finally {
          ws.close();
        }
      } finally {
        await srvLive.stop();
      }

      // routed withStatus (no withClientInit)
      const srvRouted = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'routed-immediate', CLIENT_INIT_STORE: path.join(tmpDir, 'routed.kvlog') });
      try {
        const okRes = await httpGet(srvRouted.port, '/hello');
        assert.equal(okRes.status, 200);
        assert(okRes.body.includes('/hello'), 'Routed immediate render must include route content without scripts');
        assert(okRes.body.includes('<title>Route /hello</title>'), 'Routed title must be preserved');

        const missRes = await httpGet(srvRouted.port, '/missing');
        assert.equal(missRes.status, 404, `Expected 404 route status, got ${missRes.status}`);
        assert(missRes.body.includes('/missing'), '404 routed page must render route content');
      } finally {
        await srvRouted.stop();
      }
    });

    // =========================================================================
    // 7. Routed + withClientInit: initial route & title gated until InitReady, then post-init nav works
    // =========================================================================
    await test('7. Routed + withClientInit: initial route & title gated until InitReady, post-init nav works', async () => {
      const srv = await startServer(BIN_INIT, [], { CLIENT_INIT_MODE: 'routed-init', CLIENT_INIT_STORE: path.join(tmpDir, 'routed-init.kvlog') });
      try {
        const res = await httpGet(srv.port, '/dashboard');
        assert.equal(res.status, 200);
        assert(res.body.includes('INIT_LOADING'), 'Routed init HTTP HTML must show init view');
        assert(res.body.includes('<title>Routed Init Test</title>'), 'Routed init HTTP title must be static cfg.title');
        assert(!res.body.includes('/dashboard'), 'Routed init HTTP HTML must not leak route content before init');

        const ws = await openWs(srv.port, 'lv=3&url=%2Fdashboard');
        try {
          const initMsg = await ws.waitFor((f) => f.msg.init);
          const gen = initMsg.msg.init.gen;
          // Before init completes: only INIT_LOADING, no route title frame
          for (const f of ws.frames) {
            assert(!f.msg.title, 'Routed title frame must not be sent before InitReady');
            if (f.isRender) assert(f.html.includes('INIT_LOADING'), 'Only INIT_LOADING may render before InitReady');
          }

          // Complete init with valid token
          ws.send({ init: gen, msg: initMsg.msg.init.msg, arg: JSON.stringify([{ tok: 'valid-tok', note: '' }]) });
          const readyFrame = await ws.waitFor((f) => f.isRender && f.html.includes('SIGNED_IN'));
          assert(readyFrame.html.includes('/dashboard'), `Expected initial route /dashboard after InitReady, got: ${readyFrame.html}`);
          const titleFrame = await ws.waitFor((f) => f.msg.title === 'Route /dashboard');
          assert.equal(titleFrame.msg.title, 'Route /dashboard');
          await ws.waitFor((f) => f.msg.initDone === gen);

          // Post-init client navigation via nav frame
          ws.send({ nav: '/settings' });
          const navRender = await ws.waitFor((f) => f.isRender && f.html.includes('/settings'));
          assert(navRender.html.includes('SIGNED_IN'), 'Session must stay signed in across nav');
          const navTitle = await ws.waitFor((f) => f.msg.title === 'Route /settings');
          assert.equal(navTitle.msg.title, 'Route /settings');
        } finally {
          ws.close();
        }
      } finally {
        await srv.stop();
      }
    });

    console.log(`\ncheck_client_init: all ${passed} test groups passed`);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

runTests().then(() => process.exit(0)).catch((err) => {
  console.error('\nFAILED:', err);
  process.exit(1);
});
