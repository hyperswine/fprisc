#!/usr/bin/env node
// server.js -- a minimal, zero-dependency LSP server for FP-RISC (.fpr).
// v0.2: the sol-lang server core upstreamed. Scope: the open module, plus a
// BEST-EFFORT reach into modules imported with `X = use "path"` --
// if the file can't be found or parsed, the feature silently degrades
// to single-module behaviour rather than erroring.
//
// Features:
//   documentSymbol   outline (clauses grouped, sigs folded, Type ctors,
//                    Struct/Sig members, use aliases, `>` transaction blocks)
//   definition       top-level names, ctors, members, locals; through
//   declaration      use-aliases and re-export aliases (M = mx.M) into
//                    the imported file, alias chase depth-limited
//   hover            leading `#` doc comments on any decl/member (local
//                    or imported), plus baked-in builtin docs extracted
//                    from compiler type tables and preludes (server/builtins.json)
//   diagnostics      the compiler's own report on open and save
//                    (compiler-check.js; `fpr compile --check-only`, or the
//                    bytecode compile for .sol), plus best-effort scanner
//                    hints while typing: unresolved names, a qualified
//                    member a resolved module does not define.
//   semanticTokens   conservative: only identifiers the line parser is
//                    sure about (decl names + their use sites, ctors,
//                    module aliases, builtins, clause params). Unknown
//                    identifiers are left to the TextMate grammar.

'use strict';

const fs = require('fs');
const path = require('path');
const { scanScopes } = require('./scopes');
const { unsafeCalls } = require('./unsafe-calls');
const { createChecker, compilerContext, projectRoot } = require('./compiler-check');
const toolchains = require('./toolchains');
const { createRemarkRunner } = require('./optimization-remarks');

const BUILTINS = (() => {
  try { return JSON.parse(fs.readFileSync(path.join(__dirname, 'builtins.json'), 'utf8')); }
  catch (e) { return {}; }
})();

// The realtime escapes are a .sol tier (they leave the transaction); the
// database marks them, so the set is derived rather than hardcoded.
const REALTIME = new Set(
  Object.keys(BUILTINS).filter((k) => /^Realtime/.test(BUILTINS[k].section || ''))
);

// ONE server, TWO languages. The extension of the file being edited decides
// how `use "x"` resolves -- this was pinned to '.fpr', so in every .sol file
// the import resolved to a .sol path with .fpr glued on, no module was ever
// found, and cross-module hovers, definitions and the member diagnostic all
// silently degraded. Resolution now tries the importer's own extension first
// and the sibling second, because the two profiles do import across.
const { pinBlobName } = require('./check-inputs');
const { packageCandidates } = require('./packages');
const EXTS = ['.fpr', '.sol'];
function extOf(uri) { return (uri || '').endsWith('.sol') ? '.sol' : '.fpr'; }
// the fence language for hovers, so .sol content is not labelled fpr
function fenceOf(uri) { return extOf(uri) === '.sol' ? 'sol' : 'fpr'; }
// a builtin exists in this profile? (entries are tagged fpr | sol | both)
function builtinFor(uri, name) {
  // Compiler tables spell I32.+; surface syntax can spell I32.(+).
  // Prelude record members are stored in the latter form. Accept both.
  const operator = name.match(/^([A-Za-z_][\w']*)\.(?:\(([-+*/%^!<>=&|:~]+)\)|([-+*/%^!<>=&|:~]+))$/);
  const alternate = operator && (operator[2] ? `${operator[1]}.${operator[2]}` : `${operator[1]}.(${operator[3]})`);
  const own = n => (Object.prototype.hasOwnProperty.call(BUILTINS, n) ? BUILTINS[n] : null);
  const b = own(name) || (alternate && own(alternate));
  const table = compilerDiags.get(uriToPath(uri))?.editor?.builtins;
  const key = table && [name, alternate].find(n => n && Object.hasOwn(table, n));
  if (key) {
    const variant = b?.variants?.[fenceOf(uri)] || b;
    const sig = name + ' : ' + table[key];
    const doc = variant?.sig === sig ? variant.doc : '';
    return { sig, doc, profile: fenceOf(uri), section: 'active compiler' };
  }
  if (checkEnabled() && ['myself', 'send', 'spawn', 'receive'].includes(name) && uriToPath(uri) && !key)
    return { sig: name, doc: 'Signature unavailable until verified by the selected compiler.', section: 'actor primitive', profile: fenceOf(uri) };
  if (!b) return null;
  // get, perform, handle, ... are syntax only where the effects feature is on;
  // elsewhere they are ordinary names a file may define (or misspell).
  if (EFFECT_KEYWORDS.has(name) && docs.has(uri) && !docs.get(uri).effects) return null;
  const want = extOf(uri) === '.sol' ? 'sol' : 'fpr';
  if (b.profile && b.profile !== 'both' && b.profile !== want) return null;
  return b.variants && b.variants[want] ? { ...b, ...b.variants[want] } : b;
}

// ---------------------------------------------------------------------------
// transport (identical to fpr-lang)
// ---------------------------------------------------------------------------

const traceDir = process.env.FPR_LSP_TRACE_DIR;
const traceFile = traceDir && path.join(traceDir, `lsp-freeze-${Date.now()}-${process.pid}.jsonl`);
let traceSequence = 0;
let traceFailed = false;

function trace(event) {
  if (!traceFile || traceFailed) return;
  try {
    if (traceSequence === 1 && event.phase === 'begin') fs.mkdirSync(traceDir, { recursive: true });
    // Write before dispatch without relying on the event loop to flush a stream.
    fs.appendFileSync(traceFile, JSON.stringify({ time: new Date().toISOString(), ...event }) + '\n', { mode: 0o600 });
  } catch (error) {
    traceFailed = true;
    console.error(`FP-RISC freeze trace disabled: ${error.message}`);
  }
}

let buffer = Buffer.alloc(0);
process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const headerEnd = buffer.indexOf('\r\n\r\n');
    if (headerEnd === -1) return;
    const header = buffer.slice(0, headerEnd).toString('ascii');
    const m = header.match(/Content-Length:\s*(\d+)/i);
    if (!m) { buffer = buffer.slice(headerEnd + 4); continue; }
    const len = parseInt(m[1], 10);
    const start = headerEnd + 4;
    if (buffer.length < start + len) return;
    const body = buffer.slice(start, start + len).toString('utf8');
    buffer = buffer.slice(start + len);
    let msg;
    try { msg = JSON.parse(body); } catch (e) { continue; }
    if (!traceFile || traceFailed) {
      handle(msg);
      continue;
    }
    const sequence = ++traceSequence;
    const startedAt = Date.now();
    trace({ phase: 'begin', sequence, message: msg });
    try {
      handle(msg);
    } finally {
      trace({ phase: 'end', sequence, elapsedMs: Date.now() - startedAt });
    }
  }
});

function send(obj) {
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`);
  process.stdout.write(body);
}
function reply(id, result) { send({ jsonrpc: '2.0', id, result }); }
function replyErr(id, code, message) { send({ jsonrpc: '2.0', id, error: { code, message } }); }
function notifyOut(method, params) { send({ jsonrpc: '2.0', method, params }); }

// ---------------------------------------------------------------------------
// documents + imported-module cache
// ---------------------------------------------------------------------------

const docs = new Map();      // uri -> analysis (open editors)
let moduleSettings = {};
let rootPath = '';           // from initialize: the workspace root

// ---------------------------------------------------------------------------
// workspace symbols (Ctrl+T): every top-level definition in every .fpr/.sol/.srs
// under the workspace root.  Same analyzer as open docs; cached by mtime;
// vendor/build dirs skipped; file count capped so giant trees stay snappy.
// ---------------------------------------------------------------------------
let workspaceRoots = [];
const SRS = require('./srs');
const workspaceIndex = require('./workspace-index').createIndex({
  analyze: (uri, text) => uri.endsWith('.srs') ? { decls: SRS.workspaceDecls(uri, text) } : analyze(uri, text),
  onLimit: limit => notifyOut('window/logMessage', { type: 2, message: `FP-RISC: workspace index reached its ${limit}-file limit.` }) });
function workspaceSymbols(query) { return workspaceIndex.symbols(query); }
const modCache = new Map();  // abs path -> { mtimeMs, analysis }

function uriToPath(uri) {
  if (!uri || !uri.startsWith('file://')) return null;
  return decodeURIComponent(uri.slice('file://'.length));
}
function pathToUri(p) {
  return 'file://' + p.split(path.sep).join('/').split('/').map(encodeURIComponent).join('/').replace(/^/, '');
}

// `use "dir/name#hash"`: the part before `#` finds the file, the hash names
// the version. Resolution follows the compiler: importer-relative, then the
// module home, then installed packages, then the extra roots. A pinned use whose working file is
// missing, or whose code is no longer the pinned version, resolves to the
// committed copy in the store -- the same file the compiler reads.
function splitSpec(spec) {
  const i = spec.indexOf('#');
  return i < 0 ? { name: spec, hash: '' } : { name: spec.slice(0, i), hash: spec.slice(i + 1) };
}

// The module home as the compiler sees it: the setting, FPR_HOME, else the
// compiler's own home (so the editor and the compiler read the same std),
// else the workspace root. Recomputed when settings change.
function moduleHome(fromFile) {
  const context = compilerContext(fromFile, moduleSettings, projectRoot(fromFile, rootPath));
  return context.error ? '' : context.home || rootPath || '';
}

// Resolution stats files and builds the compiler context, and the semantic
// token and diagnostic passes ask once per identifier: cache it for one
// incoming message (cleared in handle) and whenever the open buffers change.
const modulePathCache = new Map();
function modulePath(fromUri, usePath) {
  const key = fromUri + '\0' + usePath;
  if (modulePathCache.has(key)) return modulePathCache.get(key);
  const found = resolveModulePath(fromUri, usePath);
  modulePathCache.set(key, found);
  return found;
}
function resolveModulePath(fromUri, usePath) {
  const from = uriToPath(fromUri);
  if (!from) return null;
  const { name, hash } = splitSpec(usePath);
  const report = compilerDiags.get(from)?.editor;
  const legacyPin = report?.legacyPins?.get(from + '\0' + usePath);
  if (legacyPin) return legacyPin;
  if (report?.imports) {
    const edge = report.imports.find(e => e.from === from && e.spec === usePath);
    if (edge) return edge.file;
    if (hash) return null; // loading stopped before this pin was checked
  } else if (hash && report?.diagnostics.some(d => d.code === 'import')) return null;
  // Imported files without their own check can have evidence from a root.
  if (!report) {
    const choices = new Set();
    for (const result of compilerDiags.values())
      for (const edge of result.editor?.imports || [])
        if (edge.from === from && edge.spec === usePath) choices.add(edge.file);
    if (choices.size) return choices.size === 1 ? [...choices][0] : null;
  }
  const own = extOf(fromUri);
  const tries = EXTS.some((e) => name.endsWith(e))
    ? [name]
    : [name + own, ...EXTS.filter((e) => e !== own).map((e) => name + e)];
  const context = compilerContext(from, moduleSettings, projectRoot(from, rootPath));
  const home = context.error ? '' : context.home || rootPath;
  const lib = own === '.sol' && !name.includes('/') ? tries.map(t => path.join('sol', 'lib', t)) : [];
  function exists(p) {
    if (docs.has(pathToUri(p))) return true;
    try { return fs.statSync(p).isFile(); } catch (_) { return false; }
  }
  function search(roots, names) {
    for (const root of roots) {
      if (!root) continue;
      for (const t of names) {
        const p = path.resolve(root, t);
        if (exists(p)) return p;
      }
    }
    return null;
  }
  const extensions = own === '.sol' ? ['.sol', '.fpr'] : ['.fpr'];
  const found = search([path.dirname(from)], tries)
    || search([home], [...tries, ...lib])
    || packageCandidates(from, name, extensions).find(exists)
    || search(context.modulePaths, tries)
    || search(context.modulePaths, lib);
  if (hash) {
    const blob = storeBlob(from, hash);
    if (blob && (!found || !sameCode(found, blob))) return blob;
    if (!blob && checkEnabled() && !report && own === '.fpr') return null;
  }
  return found;
}

// the committed copy of a version: the project's store (where the compiler
// runs, see projectRoot), then the home's
// (a pin is b3: and 32 hex digits; its blob is .fpr/store/b3-<hex>.fpr)
function storeBlob(fromFile, hash) {
  const blob = pinBlobName(hash);
  if (!blob) return null;
  const stores = [projectRoot(fromFile, rootPath), moduleHome(fromFile)].filter(Boolean);
  for (const root of stores) {
    const p = path.join(root, '.fpr', 'store', blob);
    try { if (fs.statSync(p).isFile()) return p; } catch (e) { /* next */ }
  }
  return null;
}

// Is the working file still the committed code? Identity is the parsed
// tree, so comments and layout do not count: compare the comment-free
// lines with whitespace runs collapsed. (Close to, not exactly, the
// compiler's AST hash; a false "differs" only means navigation opens the
// committed copy, which is the version the compiler uses anyway.)
function sameCode(a, b) {
  const norm = (p) => {
    const open = docs.get(pathToUri(p));
    let text;
    try { text = open ? open.text : fs.readFileSync(p, 'utf8'); } catch (e) { return null; }
    const scanned = scanLines(text.split(/\r?\n/));
    // Never collapse literal whitespace: "a  b" and "a b" are different
    // pinned programs. Be conservative on any line touching a string; a
    // formatting-only mismatch safely falls back to the committed blob.
    return scanned.clean.map((line, i) => scanned.inString[i] || line.includes('"')
      ? JSON.stringify(line) : line.replace(/\s+/g, ' ').trim()).filter(Boolean).join('\n');
  };
  const na = norm(a);
  return na !== null && na === norm(b);
}

function loadModule(fromUri, usePath) {
  // best-effort: resolve relative to the importing file, in its own profile
  // first. A miss degrades to single-module behaviour rather than erroring.
  const p = modulePath(fromUri, usePath);
  if (!p) return null;
  const opened = docs.get(pathToUri(p));
  if (opened) return opened;
  try {
    const st = fs.statSync(p);
    const hit = modCache.get(p);
    if (hit && hit.mtimeMs === st.mtimeMs) return hit.analysis;
    const text = fs.readFileSync(p, 'utf8');
    const analysis = analyze(pathToUri(p), text);
    modCache.set(p, { mtimeMs: st.mtimeMs, analysis });
    return analysis;
  } catch (e) { return null; }
}

// A dotted name declared by signature alone (`Sys.pidOf : Int -> Int .`) is a
// global: every module that imports the declaring one, at any depth, may use
// it. Names of that shape from the imports of `doc`, plus the foreign file's.
function globalDeclarations(doc) {
  const names = new Set(foreignDeclarations(doc.uri));
  const seen = new Set([doc.uri]);
  const queue = [doc];
  while (queue.length && seen.size < 512) {
    const at = queue.shift();
    for (const d of at.decls) {
      if (at !== doc && d.name.includes('.')) names.add(d.name);
      if (!d.usePath) continue;
      const target = loadModule(at.uri, d.usePath);
      if (target && target.uri && !seen.has(target.uri)) { seen.add(target.uri); queue.push(target); }
    }
  }
  return names;
}

// Foreign declarations (sndMusic, glInit, sndPlay, ...) live in the project's
// FPR_FOREIGN file: the compiler is given it, no `use` names it, and a name
// declared there is not unresolved.  Cached by the file's mtime.
const foreignCache = new Map();
function foreignDeclarations(uri) {
  const from = uriToPath(uri);
  if (!from) return new Set();
  const context = compilerContext(from, moduleSettings, projectRoot(from, rootPath));
  // the environment's file, else the one a `--foreign=FILE` check argument names
  const args = context.settings.checkArgs || [];
  const flag = args.map((a, i) => a.startsWith('--foreign=') ? a.slice(10) : a === '--foreign' ? args[i + 1] : '').find(Boolean);
  const file = (context.env && context.env.FPR_FOREIGN) || (flag ? path.resolve(projectRoot(from, rootPath), flag) : '');
  if (!file) return new Set();
  try {
    const st = fs.statSync(file);
    const hit = foreignCache.get(file);
    if (hit && hit.mtimeMs === st.mtimeMs) return hit.names;
    const names = new Set(analyze(pathToUri(file), fs.readFileSync(file, 'utf8')).decls.map((d) => d.name));
    foreignCache.set(file, { mtimeMs: st.mtimeMs, names });
    return names;
  } catch (e) { return new Set(); }
}

// ---------------------------------------------------------------------------
// analysis: line-shaped scan of one module
// ---------------------------------------------------------------------------

const SymbolKind = {
  Module: 2, Namespace: 3, Class: 5, Method: 6, Field: 8,
  Constructor: 9, Enum: 10, Interface: 11, Function: 12,
  Variable: 13, Constant: 14, EnumMember: 22, Struct: 23, Event: 24,
};

// ONE scan of a module's lines that knows what a string can hold.  A string
// literal may span lines, and "{...}" inside it is an INTERPOLATION: code, which
// can hold strings again ("{pad 6 " " "{n}"}" nests to any depth) and braces of
// its own (a record literal).  Toggling on every quote, as this used to, read
// the code inside a nested interpolation as text and the text around it as
// code; and a line inside a multi-line string (CSS, a script) was cut at its
// first `#` as if that began a comment.
//   clean[i]  the line without its comment (string contents kept)
//   code[i]   the same length, literal TEXT blanked: quotes kept, interpolated
//             code kept (it is code: its names are uses), its braces blanked
//   inString[i]  does the line START inside a string (or its interpolation)?
const { scanLines } = require('./source-scan');
function stripComment(line) { return scanLines([line]).clean[0]; }
function blankStrings(line) { return scanLines([line]).code[0]; }

// The operations of an effect declaration on lines from..to: the fields of
// its outer braces, split at commas outside any nesting. Each is
// { name, text (the type and class after the colon), line, col }.
function effectOperations(clean, from, to) {
  const body = clean.slice(from, to + 1).join('\n');
  const open = body.indexOf('{');
  if (open === -1) return [];
  const ops = [];
  let depth = 0, start = open + 1;
  const field = (end) => {
    const raw = body.slice(start, end);
    const m = /^(\s*)([a-z_][\w']*)\s*:(?!:)([\s\S]*)$/.exec(raw);
    if (m) {
      const at = offsetToLineCol(body, start + m[1].length);
      ops.push({ name: m[2], text: m[3], line: from + at.line, col: at.col });
    }
  };
  for (let k = open + 1; k < body.length; k++) {
    const c = body[k];
    if ('([{'.includes(c)) depth++;
    else if (')]}'.includes(c)) {
      if (depth === 0) { field(k); return ops; }
      depth--;
    } else if (c === ',' && depth === 0) { field(k); start = k + 1; }
  }
  field(body.length);
  return ops;
}

const LONG_LINE = 20000;
function analyze(uri, text) {
  const lines = text.split(/\r?\n/);
  const { clean, code, inString } = scanLines(lines);
  // A line of megabytes (generated data, a fuzz case) would cost the pattern
  // scans below quadratic time. Its names are left to the compiler.
  for (let i = 0; i < lines.length; i++) if (lines[i].length > LONG_LINE) clean[i] = code[i] = '';

  // top-level starts: identifier at col 0, or a `>` transaction opener --
  // never a line that begins inside a string, so a giant multi-line string
  // (a stylesheet, a script) does not fragment into declarations
  const starts = [];
  for (let i = 0; i < lines.length; i++)
    if (!inString[i] && /^[A-Za-z_>]/.test(lines[i])) starts.push(i);
  starts.push(lines.length);

  // doc comment above a start line: contiguous `#` lines directly over it
  function docAbove(i) {
    const out = [];
    let li = i - 1;
    while (li >= 0 && /^\s*#/.test(lines[li])) {
      out.unshift(lines[li].replace(/^\s*#\s?/, ''));
      li--;
    }
    // drop divider lines (`---- section ----`) and leading/trailing blanks
    while (out.length && /^[\s=~-]*$|^-{3,}.*-{3,}$/.test(out[0])) out.shift();
    while (out.length && /^[\s=~-]*$/.test(out[out.length - 1])) out.pop();
    return out.length ? out.join('\n') : null;
  }

  const decls = [];
  const bySig = new Map();

  for (let s = 0; s < starts.length - 1; s++) {
    const i = starts[s];
    const endLine = starts[s + 1] - 1;
    const head = clean[i];
    let m;

    // `>` transaction block, or a `>!` immediate statement; the stages of a
    // `>! stage "L" { ... }` workflow are its children
    if (head[0] === '>') {
      const immediate = head[1] === '!';
      const children = [];
      for (let li = i; li <= endLine; li++)
        for (const sm of clean[li].matchAll(/\bstage\s+("[^"]*")/g))
          children.push({ name: `stage ${sm[1]}`, kind: SymbolKind.Event, line: li, col: sm.index });
      decls.push({
        name: immediate ? '>! immediate' : '> transaction', kind: SymbolKind.Event, line: i, endLine,
        detail: head.slice(immediate ? 2 : 1).trim().slice(0, 40), children, doc: docAbove(i),
      });
      continue;
    }

    // use aliases + re-export aliases can share a line
    // (`mx = use "../lib/matrix".  M = mx.M.`)
    let consumed = false;
    {
      const useRe = /([A-Za-z_][\w']*)\s*=\s*use\s*"([^"]*)"/g;
      let um;
      while ((um = useRe.exec(head)) !== null) {
        decls.push({
          name: um[1], kind: SymbolKind.Module, line: i, endLine: i,
          col: um.index, detail: `use "${um[2]}"`, usePath: um[2],
          children: [], doc: docAbove(i),
        });
        consumed = true;
      }
      const aliasRe = /(?:^|(?<=\.)\s+)([A-Za-z_][\w']*)\s*=\s*([A-Za-z_][\w']*)\.([A-Za-z_][\w']*)\s*\./g;
      let am;
      while ((am = aliasRe.exec(code[i])) !== null) {
        const col = am.index + am[0].indexOf(am[1]);
        decls.push({
          name: am[1], kind: SymbolKind.Constant, line: i, endLine: i,
          col, detail: `= ${am[2]}.${am[3]}`, aliasOf: { mod: am[2], member: am[3] },
          children: [], doc: docAbove(i),
        });
        consumed = true;
      }
    }
    if (consumed) continue;

    // Structural record type aliases, used by field paths and persistence.
    if ((m = head.match(/^(_?[A-Z][\w']*)\s*=\s*\{/)) && /:\s*/.test(clean.slice(i, endLine + 1).join('\n'))) {
      const children = [];
      for (let li = i; li <= endLine; li++) {
        for (const f of clean[li].matchAll(/([a-z_][\w']*)\s*:(?!:)/g))
          children.push({ name: f[1], kind: SymbolKind.Field, line: li, col: f.index });
      }
      decls.push({ name: m[1], kind: SymbolKind.Struct, line: i, endLine, children, detail: 'record type', doc: docAbove(i) });
      continue;
    }
    // `Name = Effect { op : T | class, ... }.`, or the keyword form
    // `effect Name { ... }.` (docs/2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
    if ((m = head.match(/^(_?[A-Z][\w']*)\s*=\s*Effect\b/)) || (m = head.match(/^effect\s+(_?[A-Z][\w']*)/))) {
      const name = m[1];
      const decl = {
        name, line: i, endLine, children: [], doc: docAbove(i), kind: SymbolKind.Interface,
        detail: 'Effect', col: head.startsWith('effect') ? head.indexOf(name) : 0, effect: true,
      };
      for (const f of effectOperations(clean, i, endLine)) {
        const cls = (f.text.match(/\|\s*(txn|deferred|observe|irreversible|compensable\s*\([^)]*\))\s*$/) || [])[1];
        decl.children.push({
          name: f.name, kind: SymbolKind.Method, line: f.line, col: f.col,
          detail: f.text.replace(/\|\s*(txn|deferred|observe|irreversible|compensable\s*\([^)]*\))\s*$/, '').replace(/\s+/g, ' ').trim() + (cls ? ` | ${cls.replace(/\s+/g, ' ')}` : ''),
          doc: docAbove(f.line),
        });
      }
      decls.push(decl);
      continue;
    }
    // `Name = Coeffect T.`, or the keyword form `coeffect Name : T.`
    if ((m = head.match(/^(_?[A-Z][\w']*)\s*=\s*Coeffect\b\s*(.*)$/)) || (m = head.match(/^coeffect\s+(_?[A-Z][\w']*)\s*:(?!:)\s*(.*)$/))) {
      const type = clean.slice(i, endLine + 1).join(' ').replace(/^.*?(?:Coeffect\b|:)/, '').replace(/\.\s*$/, '').replace(/\s+/g, ' ').trim();
      decls.push({
        name: m[1], line: i, endLine, children: [], doc: docAbove(i), kind: SymbolKind.Class,
        detail: `Coeffect ${type}`, col: head.startsWith('coeffect') ? head.indexOf(m[1]) : 0, coeffect: true,
      });
      continue;
    }

    // Type / Sig / Struct
    // a linear type carries its mark after the former: `Handle = Type 1 Int.`
    if ((m = head.match(/^(_?[A-Z][\w']*)\s*(?:[a-z_][\w']*\s+)*=\s*(Type|Sig|Struct|Layout|Record|Refine)\b(\s+1\b)?/))) {
      const name = m[1], form = m[2], linear = form === 'Type' && !!m[3];
      const body = clean.slice(i, endLine + 1).join('\n');
      const decl = {
        name, line: i, endLine, children: [], doc: docAbove(i),
        kind: form === 'Type' ? SymbolKind.Enum : form === 'Sig' ? SymbolKind.Interface : form === 'Refine' ? SymbolKind.TypeParameter : SymbolKind.Struct,
        detail: form + (linear ? ' (linear)' : ''),
      };
      if (form === 'Type') {
        const re = /[(|]\s*(_?[A-Z][\w']*)/g;
        let cm;
        while ((cm = re.exec(body)) !== null) {
          const pos = offsetToLineCol(body, cm.index + cm[0].length - cm[1].length);
          decl.children.push({ name: cm[1], kind: SymbolKind.Constructor, line: i + pos.line, col: pos.col });
        }
      } else if (form !== 'Refine') {
        const sep = form === 'Sig' || form === 'Layout' || form === 'Record' ? ':' : '=';
        for (let li = i; li <= endLine; li++) {
          const l = clean[li];
          const re = new RegExp(
            "(?:^|[{,]\\s*|^\\s+)((?:[a-z_][\\w']*)|\\((?:[^()\\s]+)\\))\\s*\\" + sep + '(?!=)', 'g');
          let mm;
          while ((mm = re.exec(l)) !== null) {
            if (li === i && mm.index === 0) continue;
            decl.children.push({
              name: mm[1].replace(/^\((.*)\)$/, '$1'),
              kind: form === 'Sig' ? SymbolKind.Method : SymbolKind.Field,
              line: li, col: mm.index + mm[0].indexOf(mm[1]),
              doc: docAbove(li),
            });
          }
        }
      }
      decls.push(decl);
      continue;
    }

    // type signature
    if ((m = head.match(/^([A-Za-z_][\w']*(?:\.[A-Za-z_][\w']*)*)\s*:(?!:)/))) {
      bySig.set(m[1], { line: i, endLine, text: clean.slice(i, endLine + 1).join('\n').trim() });
      continue;
    }

    // function clause
    if ((m = head.match(/^([A-Za-z_][\w']*(?:\.[A-Za-z_][\w']*)*)(?![\w'])/))) {
      const block = clean.slice(i, endLine + 1).join('\n');
      if (!/=/.test(block)) continue;
      const name = m[1];
      const valueBinding = new RegExp('^' + escapeRe(name) + '\\s*=(?!=)').test(block);
      const lambdaBinding = new RegExp('^' + escapeRe(name) + '\\s*=\\s*fn\\b').test(block);
      const kind = valueBinding && !lambdaBinding ? SymbolKind.Variable : SymbolKind.Function;
      const prev = decls[decls.length - 1];
      if (prev && prev.kind === SymbolKind.Function && prev.name === name) {
        prev.endLine = endLine;
        prev.clauses.push(i);
      } else {
        decls.push({
          name, kind, line: i, endLine,
          detail: '', children: [], doc: docAbove(i), clauses: [i],
        });
      }
      // several definitions may share a line:  keyE = 18.   keyR = 19.
      {
        for (const more of code[i].matchAll(/(?<=\.)\s+([a-z_][\w']*)((?:\s+[a-z_][\w']*)*)\s*=(?!=)/g)) {
          const col = more.index + more[0].indexOf(more[1]);
          decls.push({
            name: more[1], kind: more[2].trim() ? SymbolKind.Function : SymbolKind.Variable, line: i, endLine: i,
            col, detail: '', children: [], doc: null,
          });
        }
      }
      continue;
    }
  }

  for (const d of decls) {
    if (d.clauses && bySig.has(d.name)) {
      const signature = bySig.get(d.name);
      d.sigLine = signature.line;
      d.signature = signature.text;
      d.detail = signature.text.replace(/\s+/g, ' ').replace(/\.$/, '');
      if (!d.doc) d.doc = docAbove(d.sigLine);
    }
  }
  for (const [name, signature] of bySig) {
    if (!decls.some((dd) => dd.name === name)) {
      const { line, endLine, text } = signature;
      decls.push({ name, kind: text.includes('->') ? SymbolKind.Function : SymbolKind.Variable, line, sigLine: line, endLine, signature: text, detail: text.replace(/\s+/g, ' '), children: [], doc: docAbove(line) });
    }
  }
  decls.sort((a, b) => a.line - b.line || (a.col || 0) - (b.col || 0));

  // The effect expression words are keywords in Sol and in a native file
  // that declares the feature (`profile base, effects.`); elsewhere they are
  // ordinary names (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md).
  const effects = uri.endsWith('.sol') || clean.some(l => /^\s*(?:profile|unsafe)\s+[a-z]+(?:\s*,\s*[a-z]+)*\s*,\s*effects\b/.test(l));

  return { uri, text, lines, clean, code, inString, decls, effects };
}

function offsetToLineCol(s, off) {
  let line = 0, col = 0;
  for (let i = 0; i < off; i++) {
    if (s[i] === '\n') { line++; col = 0; } else col++;
  }
  return { line, col };
}

// ---------------------------------------------------------------------------
// lookups
// ---------------------------------------------------------------------------

function wordAt(doc, pos) {
  const line = doc.clean[pos.line] || '';
  // Qualified operator fields use both I32.+ and Int.(+) spellings.
  const operators = /\b([A-Za-z_][\w']*)\.(\([-+*/%^!<>=&|:~]+\)|[-+*/%^!<>=&|:~]+)/g;
  for (const match of line.matchAll(operators)) {
    const start = match.index + match[1].length + 1;
    if (pos.character >= start && pos.character < match.index + match[0].length)
      return { word: match[2], qualifier: match[1], start, end: match.index + match[0].length };
  }
  // RegExp.test(undefined) tests the string "undefined", so a cursor past the
  // end of the comment-stripped line must not count as a word character: it
  // used to walk back to the line's end and answer an empty word.
  const isW = (c) => c !== undefined && /[\w']/.test(c);
  let a = Math.min(pos.character, line.length), b = a;
  while (a > 0 && isW(line[a - 1])) a--;
  while (b < line.length && isW(line[b])) b++;
  if (a === b) return null;
  const word = line.slice(a, b);
  if (!word) return null;
  let qualifier = null;
  if (a >= 2 && line[a - 1] === '.') {
    let qa = a - 1;
    while (qa > 0 && /[\w'.]/.test(line[qa - 1])) qa--;
    if (qa < a - 1) qualifier = line.slice(qa, a - 1);
  }
  return { word, qualifier, start: a, end: b };
}

function loc(uri, line, colStart, colEnd) {
  return { uri, range: { start: { line, character: colStart }, end: { line, character: colEnd } } };
}
function nameColOnLine(doc, line, name, prefer) {
  if (prefer !== undefined) return prefer;
  const l = doc.clean[line] || '';
  const m = l.match(new RegExp("(?:^|[^\\w'])(" + escapeRe(name) + ")(?![\\w'])"));
  return m ? m.index + m[0].indexOf(m[1]) : 0;
}
function escapeRe(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }

// resolve a name in `doc` to { doc, decl, member? }, chasing use/alias
// links up to `depth` hops. Every failure returns null -- callers fall
// back to more local answers.
function resolveName(doc, name, depth) {
  if (depth <= 0) return null;
  const d = doc.decls.find((x) => x.name === name);
  if (!d) return null;
  if (d.usePath) {
    const target = loadModule(doc.uri, d.usePath);
    return target ? { kind: 'module', doc: target, decl: d } : { kind: 'local', doc, decl: d };
  }
  if (d.aliasOf) {
    const mod = resolveName(doc, d.aliasOf.mod, depth - 1);
    if (mod && mod.kind === 'module') {
      const remote = mod.doc.decls.find((x) => x.name === d.aliasOf.member);
      if (remote) return { kind: 'remote', doc: mod.doc, decl: remote };
    }
    return { kind: 'local', doc, decl: d };
  }
  return { kind: 'local', doc, decl: d };
}

// resolve a dotted qualifier: `Process` in `Process.run`, and also
// `Ops.Process` in `Ops.Process.run`, where `Ops` is a use alias and
// `Process` a declaration (an effect, a Sig, a Type) of that module.
function resolveQualifier(doc, qualifier) {
  const parts = qualifier.split('.');
  let r = resolveName(doc, parts[0], 3);
  for (const part of parts.slice(1)) {
    if (!r || r.kind !== 'module') return null;
    r = resolveName(r.doc, part, 3);
  }
  return r;
}

// Bodyless qualified signatures are global foreign declarations in native
// compilation. Sol splices them under each use-alias instead. Traverse only
// reachable imports, never unrelated workspace declarations. Recompute per
// request so open-buffer and watched import changes cannot leave a stale map.
let qualifiedCache = new Map();
function qualifiedDeclarations(doc) {
  if (qualifiedCache.has(doc)) return qualifiedCache.get(doc);
  const declarations = new Map(), sol = doc.uri.endsWith('.sol'), visited = new Set();
  let remaining = 256;
  function visit(source, prefix, depth, ancestors) {
    if (depth <= 0 || remaining <= 0 || ancestors.has(source.uri) || (!sol && visited.has(source.uri))) return;
    visited.add(source.uri); remaining--;
    const seen = new Set(ancestors); seen.add(source.uri);
    for (const decl of source.decls) {
      if (!decl.name.includes('.')) continue;
      if (source !== doc && (decl.sigLine === undefined || decl.clauses)) continue;
      const name = prefix + decl.name;
      if (!declarations.has(name)) declarations.set(name, { doc: source, decl });
    }
    for (const alias of source.decls.filter(d => d.usePath)) {
      const imported = loadModule(source.uri, alias.usePath);
      if (imported) visit(imported, sol ? prefix + alias.name + '.' : '', depth - 1, seen);
    }
  }
  visit(doc, '', sol ? 9 : 32, new Set());
  qualifiedCache.set(doc, declarations);
  return declarations;
}

// The local scopes of a document (server/scopes.js), scanned once.
function scopesOf(doc) {
  if (!doc.scopes) doc.scopes = scanScopes(doc);
  return doc.scopes;
}
// The local binding (a parameter, a statement or pattern binding, a local
// function) that `name` starting at line:col refers to, or null.
function localAt(doc, name, line, col) {
  return scopesOf(doc).lookup(name, line, col);
}
// Local shadowing guard for hovers, definitions, namespaces and completion:
// `col` is where the name starts.
function locallyBound(doc, name, line, col) {
  return !!localAt(doc, name, line, col);
}
// where the head of the (possibly qualified) word under the cursor starts
function headStart(w) { return w.start - (w.qualifier ? w.qualifier.length + 1 : 0); }

function findDefinition(uri, doc, pos, wantDeclaration) {
  const w = wordAt(doc, pos);
  if (!w) return null;
  const { word, qualifier } = w;

  if (qualifier) {
    if (locallyBound(doc, qualifier.split('.')[0], pos.line, headStart(w))) return null;
    const direct = qualifiedDeclarations(doc).get(`${qualifier}.${word}`);
    if (direct) {
      const d = direct.decl;
      return loc(direct.doc.uri, wantDeclaration && d.sigLine !== undefined ? d.sigLine : d.line, d.col || 0, (d.col || 0) + d.name.length);
    }
    const r = resolveQualifier(doc, qualifier);
    if (r?.kind === 'local' && r.decl.usePath?.includes('#')) return null;
    if (r) {
      const owner = r.kind === 'module' ? null : r.decl;
      if (r.kind === 'module') {
        // qualifier is a use-alias: member is a top-level of the imported file
        const remote = r.doc.decls.find((x) => x.name === word);
        if (remote) return loc(r.doc.uri, remote.line, nameColOnLine(r.doc, remote.line, remote.name, remote.col), nameColOnLine(r.doc, remote.line, remote.name, remote.col) + word.length);
        // a constructor (or field) of one of the module's types: JS.Name
        const member = memberOf(r.doc, word);
        if (member) return loc(r.doc.uri, member.child.line, member.child.col, member.child.col + word.length);
        // fall back to the use line itself
        return loc(uri, r.decl.line, r.decl.col || 0, (r.decl.col || 0) + qualifier.length);
      }
      if (owner) {
        const member = owner.children.find((c) => c.name === word);
        if (member) return loc(r.doc.uri, member.line, member.col, member.col + word.length);
        const col = nameColOnLine(r.doc, owner.line, owner.name, owner.col);
        return loc(r.doc.uri, owner.line, col, col + owner.name.length);
      }
    }
    // A qualified lookup must not resolve an unrelated unqualified name.
    return null;
  }

  // a parameter, a pattern or statement binding, a local function
  const local = localAt(doc, word, pos.line, w.start);
  if (local) return loc(uri, local.binding.line, local.binding.col, local.binding.col + word.length);

  const top = doc.decls.find((d) => d.name === word);
  if (top) {
    if (wantDeclaration && top.sigLine !== undefined) return loc(uri, top.sigLine, 0, word.length);
    const col = nameColOnLine(doc, top.line, word, top.col);
    return loc(uri, top.line, col, col + word.length);
  }

  for (const d of doc.decls) {
    const c = d.children.find((cc) => cc.name === word);
    if (c) return loc(uri, c.line, c.col, c.col + word.length);
  }
  return null;
}

// A constructor, field or operation `name` declared inside one of a module's
// declarations: { decl, child }.
// A Core type or constructor (Option, Some, None, Result, ...) by its bare
// name: `O.Some` resolves to it when module O declares no Some of its own.
function coreMember(uri, name) {
  if (!/^_?[A-Z]/.test(name)) return null;
  const b = builtinFor(uri, name);
  return b && (b.section === 'Constructors' || b.section === 'Types') ? b : null;
}

// `Cmd.None`: a constructor of a builtin type, named through the type (Sol
// writes "no command" this way; a bare None is the Option constructor).
function builtinConstructor(uri, type, name) {
  const b = /^_?[A-Z]/.test(name) && builtinFor(uri, type);
  const body = b && /=\s*Type\s*\((.*)\)/.exec(b.sig || '');
  return body && body[1].split('|').some(c => c.trim().split(/\s+/)[0] === name) ? b : null;
}

function memberOf(srcDoc, name) {
  for (const decl of srcDoc.decls) {
    const child = decl.children && decl.children.find((c) => c.name === name);
    if (child) return { decl, child };
  }
  return null;
}

// ---------------------------------------------------------------------------
// hover
// ---------------------------------------------------------------------------

function declHeadLine(d, srcDoc) {
  if (d.sigLine !== undefined) return d.signature || srcDoc.clean[d.sigLine].trim();
  return (srcDoc.clean[d.line] || '').trim().replace(/\s+/g, ' ').slice(0, 100);
}

function hoverFor(uri, doc, pos) {
  const raw = doc.lines[pos.line] || '';
  // Non-word builtin syntax must be recognized as a token too.
  const special = /^\s*#:/.exec(raw);
  if (special && pos.character >= special[0].length - 2 && pos.character < special[0].length) {
    return { contents: { kind: 'markdown', value: renderBuiltin('#:', builtinFor(uri, '#:'), uri) } };
  }
  const clean = doc.clean[pos.line] || '';
  const symbol = /[-+*/%^!<>=&|:~]+/g;
  for (const match of clean.matchAll(symbol)) {
    if (pos.character < match.index || pos.character >= match.index + match[0].length) continue;
    // '>' describes a Sol top-level effect only, never a comparison.
    if ((match[0] === '>' || match[0] === '>!') && clean.slice(0, match.index).trim()) continue;
    if (match.index && /[.]/.test(clean[match.index - 1])) continue;
    const b = builtinFor(uri, match[0]);
    if (b) return { contents: { kind: 'markdown', value: renderBuiltin(match[0], b, uri) } };
  }

  // typed holes: '?' is not a word character -- detect ?name / ?? around
  // the cursor and hover their doc entries
  {
    const line = doc.lines[pos.line] || '';
    let a = pos.character;
    while (a > 0 && /[\w'?]/.test(line[a - 1])) a--;
    const m = /^(\?\?|\?[a-z][\w']*)/.exec(line.slice(a));
    if (m && pos.character <= a + m[0].length) {
      const key = m[0] === '??' ? '??' : '?name';
      const b = builtinFor(uri, key);
      if (b) {
        const range = { start: { line: pos.line, character: a }, end: { line: pos.line, character: a + m[0].length } };
        return { contents: { kind: 'markdown', value: '```\n' + b.sig + '\n```\n' + b.doc }, range };
      }
    }
  }
  const literal = /@[A-Za-z_][\w.']*/g;
  let lm;
  while ((lm = literal.exec(doc.lines[pos.line] || ''))) {
    if (pos.character >= lm.index && pos.character < lm.index + lm[0].length) {
      const b = builtinFor(uri, '@');
      return { contents: { kind: 'markdown', value: renderBuiltin('@', b, uri) } };
    }
  }
  const w = wordAt(doc, pos);
  if (!w) return null;
  const { word, qualifier } = w;
  const range = { start: { line: pos.line, character: w.start }, end: { line: pos.line, character: w.end } };
  const md = (s) => ({ contents: { kind: 'markdown', value: s }, range });

  const local = localAt(doc, (qualifier || word).split('.')[0], pos.line, headStart(w));
  if (local) {
    if (qualifier) return null;      // a field of a local record: its type is the compiler's to say
    const what = { parameter: 'parameter', variable: 'local binding', function: 'local function' }[local.binding.kind];
    const site = (doc.clean[local.binding.line] || '').trim().replace(/\s+/g, ' ');
    return md('```' + fenceOf(uri) + '\n' + word + '\n```\n\n*' + what + (local.declaration ? '' : `, bound at line ${local.binding.line + 1}: \`${site.slice(0, 80).replace(/`/g, "'")}\``) + '*');
  }

  // 1. qualified through a declaration or module/alias
  if (qualifier) {
    const direct = qualifiedDeclarations(doc).get(`${qualifier}.${word}`);
    if (direct) return md(renderDecl(direct.decl, direct.doc, `${qualifier}.${word}`, uri));
    const r = resolveQualifier(doc, qualifier);
    if (r?.kind === 'local' && r.decl.usePath?.includes('#')) return null;
    if (r) {
      if (r.kind === 'module') {
        const remote = r.doc.decls.find((x) => x.name === word);
        if (remote) return md(renderDecl(remote, r.doc, `${qualifier}.${word}`, uri));
        const member = memberOf(r.doc, word);
        if (member) {
          if (member.decl.effect) return md(renderOperation(member.decl, member.child, uri));
          const line = (r.doc.clean[member.child.line] || '').trim().replace(/,\s*$/, '');
          return md('```' + fenceOf(uri) + '\n' + line + '\n```' + (member.child.doc ? '\n\n' + member.child.doc : '') + `\n\n*member of \`${qualifier}.${member.decl.name}\`*`);
        }
        const core = coreMember(uri, word);
        if (core) return md(renderBuiltin(word, core, uri));
      } else {
        const member = r.decl.children && r.decl.children.find((c) => c.name === word);
        if (member) {
          const memberDoc = member.doc ? '\n\n' + member.doc : '';
          if (r.decl.effect) return md(renderOperation(r.decl, member, uri) + memberDoc);
          const line = (r.doc.clean[member.line] || '').trim().replace(/,\s*$/, '');
          return md('```' + fenceOf(uri) + '\n' + line + '\n```' + memberDoc + `\n\n*member of \`${r.decl.name}\`*`);
        }
      }
    }
    if (r) return null; // A source namespace shadows the builtin namespace.
    const q = builtinFor(uri, `${qualifier}.${word}`);
    if (q) return md(renderBuiltin(`${qualifier}.${word}`, q, uri));
    const owner = builtinConstructor(uri, qualifier, word);
    if (owner) return md(renderBuiltin(qualifier, owner, uri));
    return null;
  }

  // 2. local decl
  const top = doc.decls.find((d) => d.name === word);
  if (top) return md(renderDecl(top, doc, word, uri));

  // 3. member of any local Type/Sig/Struct
  for (const d of doc.decls) {
    const c = d.children.find((cc) => cc.name === word);
    if (c) {
      if (d.effect) return md(renderOperation(d, c, uri) + (c.doc ? '\n\n' + c.doc : ''));
      const line = (doc.clean[c.line] || '').trim();
      return md('```' + fenceOf(uri) + '\n' + line + '\n```' + (c.doc ? '\n\n' + c.doc : '') + `\n\n*member of \`${d.name}\`*`);
    }
  }

  // 4. builtin
  const b = builtinFor(uri, word);
  if (b) return md(renderBuiltin(word, b, uri));

  return null;
}


// an effect operation: `perform Process.run : ProcessSpec -> Result ... | txn`
function renderOperation(effect, op, uri) {
  return '```' + fenceOf(uri) + '\n' + `${effect.name}.${op.name} : ${op.detail}` + '\n```' +
    `\n\n*operation of the effect \`${effect.name}\`: \`perform ${effect.name}.${op.name} ...\`, handled by \`handle ${effect.name}.${op.name} ... -> ... in { ... }\`*`;
}

function resourceHover(summary) {
  // Keep equations as code, including unknown dependencies; never label these
  // portable work units as CPU cycles or a wall-clock guarantee.
  const clean = s => String(s).replace(/`/g, "'").replace(/[\r\n]/g, ' ');
  const lines = [];
  for (const [key, title, unit] of [['work', 'Work', 'abstract ops'], ['allocation', 'Allocation', 'requested bytes']]) {
    const b = summary.inferred[key];
    lines.push(`${title}: ${b.status === 'unknown' ? 'unknown; equation ' : '<= '}${clean(b.display)} ${unit}${b.status === 'conditional' ? ', while every Int stays small' : ''}`);
    if (b.unknowns.length) lines.push(`  Unknown dependencies: ${b.unknowns.map(clean).join(', ')}`);
    if (b.assumes && b.assumes.length) lines.push(`  Not proved small: ${b.assumes.map(clean).join(', ')}`);
    if (summary.declared[key]) lines.push(`Declared ${title.toLowerCase()}: <= ${clean(summary.declared[key].display)} ${unit}`);
  }
  if (summary.domains.length) lines.push(`Requires: ${summary.domains.map(clean).join('; ')}`);
  lines.push('Stack: not inferred', 'Target time: unavailable');
  return '\n\nInferred resources (native source model):\n\n```text\n' + lines.join('\n') + '\n```';
}

// The compiler names fresh type variables y170, k165...; show them as a, b, c
// (letters the type does not already use), in order of appearance.
function readableType(type) {
  const fresh = /\b[a-z]\d+\b(?!\s*:)/g;
  const used = new Set(type.match(/\b[a-z]\b(?!\s*:)/g) || []);
  const names = new Map();
  const letters = 'abcdefghijklmnopqrstuvwxyz'.split('').filter(l => !used.has(l));
  return type.replace(fresh, v => {
    if (!names.has(v)) names.set(v, letters[names.size] || `t${names.size + 1}`);
    return names.get(v);
  });
}

// Why a definition without a signature has no inferred type to show.
function missingTypeNote(srcDoc, d) {
  const file = uriToPath(srcDoc.uri);
  let checked = false;
  for (const result of compilerDiags.values()) {
    const report = result.editor;
    if (!report || !(report.inputs || []).some(i => i.file === file)) continue;
    checked = true;
    if (!report.ok && compilerDiagsFor(file).some(x => x.range && x.range.start.line >= d.line && x.range.start.line <= (d.endLine ?? d.line)))
      return 'no inferred type: this definition has an error';
  }
  if (checked) return 'no inferred type: the compiler gave none for this definition';
  const open = docs.get(srcDoc.uri);
  let disk = null;
  try { disk = fs.readFileSync(file, 'utf8'); } catch (_) { /* unsaved new file */ }
  if (open && disk !== null && open.text !== disk) return 'no inferred type yet: save the file to check it';
  return checkEnabled() ? 'no inferred type yet: the file has not been checked' : 'no inferred type: compiler checks are off (fpr.check)';
}

function renderDecl(d, srcDoc, label, uri) {
  let head = declHeadLine(d, srcDoc);
  let note = '';
  if (d.sigLine === undefined && !d.usePath) {
    const file = uriToPath(srcDoc.uri);
    let found = false;
    for (const result of compilerDiags.values()) {
      const type = result.editor && result.editor.types.find(t => t.file === file && t.start.line === d.line && (t.name === d.name || t.name.endsWith('.' + d.name)));
      if (type) { head = `${label} : ${readableType(type.type)}\n${head}`; found = true; break; }
    }
    if (!found) note = '\n\n*' + missingTypeNote(srcDoc, d) + '*';
  }
  if (d.usePath) head = `${d.name} = use "${d.usePath}"`;
  let out = '```' + fenceOf(uri || srcDoc.uri) + '\n' + head + '\n```' + note;
  if (d.doc) out += '\n\n' + d.doc;
  if (!d.usePath && fenceOf(uri || srcDoc.uri) !== 'sol') {
    const file = uriToPath(srcDoc.uri);
    for (const result of compilerDiags.values()) {
      const resource = result.editor && (result.editor.resources || []).find(r =>
        r.file === file && (r.start.line === d.line || r.start.line === d.sigLine) && r.name === d.name);
      if (resource) { out += resourceHover(resource.summary); break; }
      if (result.editor && result.editor.resourceStatus === 'budget-limited' &&
          result.editor.types.some(t => t.file === file && (t.start.line === d.line || t.start.line === d.sigLine) && t.name === d.name)) {
        out += '\n\nResource inference: analysis budget reached; bounds unavailable.';
        break;
      }
    }
  }
  if (d.usePath) {
    const target = loadModule(srcDoc.uri, d.usePath);
    if (target) {
      const names = target.decls.filter((x) => x.kind !== SymbolKind.Event).map((x) => x.name).slice(0, 12);
      out += `\n\n*module — exports: ${names.join(', ')}${target.decls.length > 12 ? ', …' : ''}*`;
    }
  }
  return out;
}

function renderBuiltin(name, b, uri) {
  const fence = fenceOf(uri);
  let out = '```' + fence + '\n' + b.sig.replace(/\s+•\s+/g, '\n') + '\n```';
  if (b.doc) out += '\n\n' + b.doc;
  const where = b.profile === 'both' ? 'fpr + sol' : b.profile;
  out += `\n\n*builtin (${where}) — ${b.section}*`;
  if (REALTIME.has(name)) {
    out = '⚠ **realtime escape — bypasses the transaction**\n\n' + out;
  }
  return out;
}

// ---------------------------------------------------------------------------
// diagnostics -- CONFIDENT ONLY. The single check: `X.y` where X is a use
// alias whose file was found AND parsed to a non-trivial module (>= 3
// decls), and y is neither a top-level decl nor any decl's child there.
// Everything the parser is less sure about stays silent.
// ---------------------------------------------------------------------------

// The scanner reports names it cannot resolve, not compiler errors. Dynamic
// record members and type-variable positions are deliberately left to the compiler.
function unresolvedDiagnostics(doc) {
  const covered = new Set();
  const data = semanticTokens(doc).data;
  let line = 0, col = 0;
  for (let i = 0; i < data.length; i += 5) {
    line += data[i]; col = data[i] ? data[i + 1] : col + data[i + 1];
    covered.add(`${line}:${col}`);
  }
  // The code view: comments cut and string TEXT blanked, by the one scan that
  // knows a string can hold "{interpolated "code"}" with strings of its own.
  // Interpolated code stays: its names are uses. Path literals are not names.
  const masked = doc.code.map(l => l.replace(/@[^\s;,)\]}]*/g, x => ' '.repeat(x.length)));
  const scopes = scopesOf(doc);
  const types = new Set(['Int', 'List', 'String', 'Bool', 'Unit', 'F32', 'F64', 'I32', 'I64', 'Word', 'Addr', 'Vector', 'SString', 'Result', 'True', 'False', 'Nil', 'Cons', 'Ok', 'Err']);
  const foreignNames = globalDeclarations(doc);
  const namespaces = new Set([...Object.keys(BUILTINS).filter(n => builtinFor(doc.uri, n) && n.includes('.')), ...doc.decls.map(d => d.name).filter(n => n.includes('.')), ...[...foreignNames].filter(n => n.includes('.'))].map(n => n.split('.')[0]));
  const diagnostics = [];
  for (const d of doc.decls) {
    if (!d.clauses) continue;
    for (let ci = 0; ci < d.clauses.length; ci++) {
      const from = d.clauses[ci];
      const to = ci + 1 < d.clauses.length ? d.clauses[ci + 1] - 1 : d.endLine;
      const block = masked.slice(from, to + 1).join('\n');
      // These constructs are valid bindings even where semantic highlighting
      // does not yet model their scope. Avoid claiming they are undefined.
      const additional = new Set();
      for (const m of block.matchAll(/\bfn\s+([a-z_][\w']*(?:\s+[a-z_][\w']*)*)\s*->/g))
        for (const name of m[1].split(/\s+/)) additional.add(name);
      for (const m of block.matchAll(/(?:^|[;\n]|->)\s*([a-z_][\w']*(?:\s+[a-z_][\w']*)*)\s*=(?!=)/g))
        for (const name of m[1].split(/\s+/)) additional.add(name);
      // a tuple, list or record pattern binds: `p = (x, y, z) = q` too, so the
      // clause's own body marker can open one.  `{ base | field = ... }` is a
      // record update, not a pattern: those fields are uses, not binders.
      for (const m of block.matchAll(/(?:^|[;\n]|->|=(?!=))\s*([([{][^=;|\n]+)=(?!=)/g))
        for (const name of m[1].match(/[a-z_][\w']*/g) || []) additional.add(name);
      // a constructor pattern that opens a body statement binds its lowercase
      // arguments: `An kind s fz fc tz tc t done = m.anim` binds all eight,
      // qualified constructor or not.  A Type names its fields by position,
      // so the scanner cannot know them any other way.
      for (const m of block.matchAll(
        /^\s*(_?[A-Z][\w']*(?:\.[A-Za-z_][\w']*)*\s+[a-z_][\w']*(?:\s+[a-z_][\w']*)*)\s*=(?!=)/gm))
        for (const name of m[1].match(/[a-z_][\w']*/g) || []) additional.add(name);
      // a handler arm binds its parameters:
      // `handle Process.run spec -> ... | Log.say msg -> ... in { ... }`
      if (doc.effects)
        for (const m of block.matchAll(/(?:\bhandle|\|)\s*_?[A-Z][\w']*(?:\.[A-Za-z_][\w']*)*\.[a-z_][\w']*((?:\s+[a-z_][\w']*)*)\s*->/g))
          for (const name of m[1].match(/[a-z_][\w']*/g) || []) additional.add(name);
      for (const name of foreignNames) additional.add(name);
      for (let li = from; li <= to; li++) {
        const source = masked[li] || '';
        for (const m of source.matchAll(/[A-Za-z_][\w']*/g)) {
          const name = m[0], col = m.index;
          if (covered.has(`${li}:${col}`) || isKeyword(doc, name) || types.has(name) || namespaces.has(name) || name === '_' || additional.has(name)) continue;
          if (name === 'when' || scopes.specWords.has(`${li}:${col}`) || scopes.lookup(name, li, col)) continue;
          // Field selections need inferred record types. Path literals, holes,
          // record labels and type annotations are not free expression names.
          const before = source.slice(0, col), after = source.slice(col + name.length);
          if (/[0-9]$/.test(before)) continue;
          if (/[.@?]$/.test(before) || /(?:^|[^\w'])[@?][\w.']*$/.test(before + name)) continue;
          if (/^\s*:(?!:)/.test(after) || /^\s*=(?!=)/.test(after)) continue;
          if (li === from && col === nameColOnLine(doc, from, d.name)) continue;
          diagnostics.push({
            range: { start: { line: li, character: col }, end: { line: li, character: col + name.length } },
            severity: 3, source: 'fpr', code: 'unresolved-name',
            message: `Cannot resolve '${name}' (best-effort source scan).`,
          });
        }
      }
    }
  }
  return diagnostics;
}

// ---------------------------------------------------------------------------
// compiler diagnostics: checked file -> Map(path -> diags). A check of one
// file can report into another (an imported module), so a file's compiler
// diagnostics are the union over every check that named it.
// ---------------------------------------------------------------------------

const compilerDiags = new Map();

function compilerDiagsFor(file) {
  const all = new Map();
  for (const byPath of compilerDiags.values()) for (const d of byPath.get(file) || []) all.set(JSON.stringify(d), d);
  return [...all.values()];
}

function checkEnabled() { return moduleSettings.check !== false; }

function readOpen(file) {
  const direct = docs.get(pathToUri(file));
  if (direct) return direct.text;
  let real; try { real = fs.realpathSync(file); } catch (_) { return null; }
  for (const [uri, doc] of docs) {
    try { if (fs.realpathSync(uriToPath(uri)) === real) return doc.text; } catch (_) { /* absent */ }
  }
  return null;
}

const checker = createChecker({
  settings: () => moduleSettings,
  workspaceRoot: () => rootPath,
  readOpen,
  readText: (p) => {
    try { return fs.readFileSync(p, 'utf8'); } catch (e) { /* unsaved or gone */ }
    const open = docs.get(pathToUri(p));
    return open ? open.text : null;
  },
  onResult: (file, byPath) => {
    qualifiedCache.clear(); modulePathCache.clear(); tokenCache = new WeakMap();
    const before = compilerDiags.get(file);
    if (byPath && docs.has(pathToUri(file))) compilerDiags.set(file, byPath);
    else compilerDiags.delete(file);
    republish(new Set([...(before ? before.keys() : []), ...(byPath ? byPath.keys() : []), file]));
  },
  onMissing: (compiler, e) => notifyOut('window/showMessage', {
    type: 2,
    message: `FP-RISC: could not run the compiler '${compiler}' (${e.code || e.message}); compiler diagnostics are off. Set fpr.compilerPath or fpr.home.`,
  }),
});

// Explicit remark requests never replace ordinary checking diagnostics.
let remarkDiags = new Map();
const remarkRunner = createRemarkRunner({
  settings: () => moduleSettings,
  workspaceRoot: () => rootPath,
  readOpen: file => {
    const direct = docs.get(pathToUri(file));
    if (direct) return direct.text;
    let real; try { real = fs.realpathSync(file); } catch (_) { return null; }
    for (const [uri, doc] of docs) {
      try { if (fs.realpathSync(uriToPath(uri)) === real) return doc.text; } catch (_) { /* absent */ }
    }
    return null;
  },
  onResult: byPath => {
    const changed = new Set([...remarkDiags.keys(), ...byPath.keys()]);
    remarkDiags = byPath; republish(changed);
  },
  onInvalidated: message => notifyOut('fpr/remarksInvalidated', { message }),
});

function checkDoc(uri) {
  const file = uriToPath(uri);
  if (file && checkEnabled()) checker.check(file);
}

function dropCheck(uri) {
  const file = uriToPath(uri);
  if (!file) return;
  checker.forget(file);
  const before = compilerDiags.get(file);
  compilerDiags.delete(file);
  if (before) republish(new Set(before.keys()));
}

function republish(files) {
  for (const f of files) {
    const uri = pathToUri(f);
    const doc = docs.get(uri);
    if (doc) publishDiagnostics(uri, doc);
    else notifyOut('textDocument/publishDiagnostics', { uri, diagnostics: [] });
  }
}

// While one incoming message is handled, publishing only marks the uri: an
// edit asks several times (the invalidated check, then the new buffer, then
// every other open file) and each scan costs the whole file. handle()
// publishes each marked uri once, against the buffer current at its end.
let pendingPublish = null;
function publishDiagnostics(uri, doc) {
  if (pendingPublish) { pendingPublish.add(uri); return; }
  publishNow(uri, doc);
}
function flushPublish() {
  const uris = pendingPublish; pendingPublish = null;
  for (const uri of uris || []) {
    const doc = docs.get(uri);
    if (doc) publishNow(uri, doc);
  }
}
function publishNow(uri, doc) {
  const diags = moduleSettings.unresolvedNames === false ? [] : unresolvedDiagnostics(doc);
  if (moduleSettings.unsafeCalls === true) diags.push(...unsafeCalls(doc, { locallyBound, resolveName, builtinFor }));
  const globals = moduleSettings.unresolvedNames !== false ? globalDeclarations(doc) : new Set();
  // `Elf.Host.tool` is an operation of the module's effect, not `Host.tool`
  const qre = /(?<![\w'.])([A-Za-z_][\w']*)\.([a-z_][\w']*)/g;
  for (let li = 0; moduleSettings.unresolvedNames !== false && li < doc.code.length; li++) {
    let m;
    qre.lastIndex = 0;
    while ((m = qre.exec(doc.code[li])) !== null) {
      const [_, qual, member] = m;
      const alias = doc.decls.find((d) => d.name === qual && d.usePath);
      if (!alias) {
        const namespace = Object.keys(BUILTINS).some(n => n.startsWith(qual + '.') && builtinFor(uri, n));
        if (namespace && !resolveName(doc, qual, 3) && !builtinFor(uri, qual + '.' + member) && !doc.decls.some(d => d.name === qual + '.' + member)
            && !globals.has(qual + '.' + member)) {
          const col = m.index + qual.length + 1;
          diags.push({ range: { start: { line: li, character: col }, end: { line: li, character: col + member.length } }, severity: 3, source: 'fpr', code: 'unresolved-name', message: `Cannot resolve '${qual}.${member}' (best-effort source scan).` });
        }
        continue;
      }
      const target = loadModule(doc.uri, alias.usePath);
      if (!target || target.decls.length < 3) continue;
      const found = target.decls.some((d) => d.name === member)
        || target.decls.some((d) => d.children.some((c) => c.name === member));
      if (found) continue;
      const col = m.index + qual.length + 1;
      diags.push({
        range: { start: { line: li, character: col }, end: { line: li, character: col + member.length } },
        severity: 3, // Information
        source: 'fpr',
        // name the file that was actually read, not a guessed extension
        message: `no top-level '${member}' found in ${path.basename(modulePath(doc.uri, alias.usePath) || alias.usePath)} (best-effort scan)`,
      });
    }
  }
  diags.push(...compilerDiagsFor(uriToPath(uri)));
  diags.push(...(remarkDiags.get(uriToPath(uri)) || []));
  notifyOut('textDocument/publishDiagnostics', { uri, diagnostics: diags });
}


// ---------------------------------------------------------------------------
// semantic tokens -- conservative. A token is emitted only when the line
// parser KNOWS what a name is: a declared name (function/type/module
// alias), a declared constructor, a builtin from builtins.json, a member
// reached through a resolvable qualifier, or a clause parameter (pattern
// binders of the enclosing clause head, incl. `p <- e` guard binds).
// Anything ambiguous emits nothing and keeps its TextMate color.
// ---------------------------------------------------------------------------

const TOKEN_TYPES = ['namespace', 'type', 'enumMember', 'function', 'parameter', 'variable', 'property', 'typeParameter'];
const TOKEN_MODS = ['defaultLibrary', 'declaration'];
const TT = Object.fromEntries(TOKEN_TYPES.map((t, i) => [t, i]));
const TM = { defaultLibrary: 1, declaration: 2 };

function declarationToken(d) {
  if (d.usePath || d.aliasOf) return TT.namespace;
  if (d.kind === SymbolKind.Function) return TT.function;
  if (d.kind === SymbolKind.Variable || d.kind === SymbolKind.Constant) return TT.variable;
  if (d.kind === SymbolKind.Constructor) return TT.enumMember;
  return TT.type;
}
// The namespaces builtin names live in, for a file's profile: `Vector` and
// `Proc`, and `Cap` of `Cap.Serial`. Computed once per profile.
const builtinSpaceCache = new Map();
function builtinNamespaces(uri) {
  const profile = extOf(uri);
  if (!builtinSpaceCache.has(profile)) {
    const spaces = new Set();
    for (const name of Object.keys(BUILTINS)) {
      if (!/^[A-Za-z_][\w']*\./.test(name) || !builtinFor(profile === '.sol' ? 'x.sol' : 'x.fpr', name)) continue;
      const parts = name.split('.');
      for (let i = 1; i < parts.length; i++) if (/^[A-Za-z_][\w']*$/.test(parts[i - 1])) spaces.add(parts.slice(0, i).join('.'));
    }
    builtinSpaceCache.set(profile, spaces);
  }
  return builtinSpaceCache.get(profile);
}
function builtinToken(name) {
  // Prelude type/structure names also occur in the reference database.
  // Their presence there must not override the grammar with a function token.
  return /^_?[A-Z][\w']*$/.test(name) ? TT.type : TT.function;
}

const KEYWORDS = new Set(['case', 'of', 'fn', 'use', 'Type', 'Sig', 'Struct', 'Layout', 'Effect', 'Coeffect', 'Record', 'Refine', 'if', 'then', 'else', 'and', 'or', 'profile', 'unsafe', 'measure']);
// effect expression words: keywords only where the feature is on (doc.effects)
const EFFECT_KEYWORDS = new Set(['perform', 'forward', 'exit', 'handle', 'with', 'managed', 'as', 'in', 'get', 'stage']);
function isKeyword(doc, word) { return KEYWORDS.has(word) || (doc.effects && EFFECT_KEYWORDS.has(word)); }

// One edit publishes diagnostics twice (the new buffer, then the cancelled
// check's republish) and both scan the tokens: keep them for one message.
let tokenCache = new WeakMap();
function semanticTokens(doc) {
  if (!tokenCache.has(doc)) tokenCache.set(doc, scanSemanticTokens(doc));
  return tokenCache.get(doc);
}
function scanSemanticTokens(doc) {
  const scopes = scopesOf(doc);
  // absolute tokens [line, col, len, type, mods], sorted later, then delta-encoded
  const toks = [];
  const push = (line, col, len, type, mods) => toks.push([line, col, len, type, mods || 0]);

  // index the module's names once
  const qualifiedDecls = qualifiedDeclarations(doc);
  const namespaces = new Set();
  for (const name of qualifiedDecls.keys()) {
    const parts = name.split('.');
    for (let i = 1; i < parts.length; i++) namespaces.add(parts.slice(0, i).join('.'));
  }
  const builtinSpaces = builtinNamespaces(doc.uri);
  const byName = new Map();
  for (const d of doc.decls) {
    if (!byName.has(d.name)) byName.set(d.name, d);
  }
  const ctorOwner = new Map();
  for (const d of doc.decls) for (const c of d.children) {
    if (c.kind === SymbolKind.Constructor && !ctorOwner.has(c.name)) ctorOwner.set(c.name, d);
  }
  const LOCAL = { parameter: TT.parameter, variable: TT.variable, function: TT.function };

  const idRe = /[A-Za-z_][\w']*/g;
  for (let li = 0; li < doc.code.length; li++) {
    const line = doc.code[li];
    let m;
    idRe.lastIndex = 0;
    while ((m = idRe.exec(line)) !== null) {
      const word = m[0];
      const col = m.index;
      const before = line[col - 1];
      if (/[0-9]/.test(before || '')) continue;          // 10f, 1e3: a literal's suffix
      if (before !== '.' && isKeyword(doc, word) && !(EFFECT_KEYWORDS.has(word) && scopes.lookup(word, li, col))) continue;
      const qualified = before === '.';
      const key = `${li}:${col}`;
      // a record label or a field selection; a type variable
      if (scopes.props.has(key)) { push(li, col, word.length, TT.property); continue; }
      if (scopes.typeParams.has(key)) { push(li, col, word.length, TT.typeParameter); continue; }
      if (scopes.specWords.has(key)) { push(li, col, word.length, TT.function, 1); continue; }

      if (qualified) {
        // find the qualifier
        let qa = col - 1;
        while (qa > 0 && /[\w'.]/.test(line[qa - 1])) qa--;
        const qual = line.slice(qa, col - 1);
        if (!qual || locallyBound(doc, qual.split('.')[0], li, qa)) continue;
        const direct = qualifiedDecls.get(qual + '.' + word);
        if (direct) {
          const d = direct.decl;
          const isDeclaration = direct.doc === doc && li === d.line && col === (d.col || 0) + d.name.length - word.length;
          push(li, col, word.length, declarationToken(d), isDeclaration ? TM.declaration : 0); continue;
        }
        if (namespaces.has(qual + '.' + word)) { push(li, col, word.length, TT.namespace); continue; }
        const r = resolveQualifier(doc, qual);
        if (r && r.kind === 'module') {
          const remote = r.doc.decls.find((x) => x.name === word);
          if (remote) { push(li, col, word.length, declarationToken(remote)); continue; }
          // a constructor or field of one of the module's types: JS.Name
          const member = memberOf(r.doc, word);
          if (member) push(li, col, word.length, member.child.kind === SymbolKind.Constructor ? TT.enumMember : TT.property);
          else {
            // O.Some, O.Option: a Core type or constructor, reachable
            // through a module that does not declare it
            const core = coreMember(doc.uri, word);
            if (core) push(li, col, word.length, core.section === 'Constructors' ? TT.enumMember : TT.type, TM.defaultLibrary);
          }
          continue;
        }
        if (r && r.decl.children && r.decl.children.some((c) => c.name === word)) {
          push(li, col, word.length, TT.property);
          continue;
        }
        if (builtinFor(doc.uri, qual + '.' + word)) { push(li, col, word.length, builtinToken(qual + '.' + word), TM.defaultLibrary); continue; }
        if (builtinSpaces.has(qual + '.' + word)) push(li, col, word.length, TT.namespace, TM.defaultLibrary);
        else if (builtinConstructor(doc.uri, qual, word)) push(li, col, word.length, TT.enumMember, TM.defaultLibrary);
        continue;
      }

      // a parameter, a pattern or statement binding, a local function:
      // these shadow declarations and builtins alike
      const local = scopes.lookup(word, li, col);
      if (local) {
        push(li, col, word.length, LOCAL[local.binding.kind], local.declaration ? TM.declaration : 0);
        continue;
      }
      // a qualifier: `Int.toString`, not the `Int.` that ends a signature
      const dotted = line[col + word.length] === '.' && /[A-Za-z_(]/.test(line[col + word.length + 1] || '');
      if (dotted && namespaces.has(word)) { push(li, col, word.length, TT.namespace); continue; }
      const d = byName.get(word);
      if (d) {
        const isDeclSite = li === d.line && col === (d.col !== undefined ? d.col : nameColOnLine(doc, d.line, d.name));
        const mods = isDeclSite ? TM.declaration : 0;
        if (d.usePath || d.aliasOf) { push(li, col, word.length, TT.namespace, mods); continue; }
        if (d.kind === SymbolKind.Function || d.kind === SymbolKind.Variable) { push(li, col, word.length, declarationToken(d), mods); continue; }
        push(li, col, word.length, TT.type, mods); continue;
      }
      if (ctorOwner.has(word)) { push(li, col, word.length, TT.enumMember); continue; }
      // Vector.push, F64.sqrt: the head of a builtin's qualified name
      if (dotted && builtinSpaces.has(word) && /^_?[A-Z]/.test(word)) { push(li, col, word.length, TT.namespace, TM.defaultLibrary); continue; }
      if (builtinFor(doc.uri, word)) { push(li, col, word.length, builtinToken(word), TM.defaultLibrary); continue; }
      // unknown: emit nothing
    }
  }

  toks.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const data = [];
  let pl = 0, pc = 0;
  for (const [l, c, len, type, mods] of toks) {
    data.push(l - pl, l === pl ? c - pc : c, len, type, mods);
    pl = l; pc = c;
  }
  return { data };
}

// ---------------------------------------------------------------------------
// documentSymbol
// ---------------------------------------------------------------------------

function documentSymbols(doc) {
  return doc.decls.map((d) => {
    const col = nameColOnLine(doc, d.line, d.kind === SymbolKind.Event ? '>' : d.name, d.col);
    const nameLen = d.kind === SymbolKind.Event ? (d.name.startsWith('>!') ? 2 : 1) : d.name.length;
    return {
      name: d.name,
      detail: d.detail || '',
      kind: d.kind,
      range: {
        start: { line: d.sigLine !== undefined ? Math.min(d.sigLine, d.line) : d.line, character: 0 },
        end: { line: d.endLine, character: (doc.lines[d.endLine] || '').length },
      },
      selectionRange: {
        start: { line: d.line, character: col },
        end: { line: d.line, character: col + nameLen },
      },
      children: d.children.map((c) => ({
        name: c.name, detail: c.detail || '', kind: c.kind,
        range: { start: { line: c.line, character: c.col }, end: { line: c.line, character: c.col + c.name.length } },
        selectionRange: { start: { line: c.line, character: c.col }, end: { line: c.line, character: c.col + c.name.length } },
        children: [],
      })),
    };
  });
}

// Completion uses the same declarations and profile-filtered reference as hover.
// A name that starts with `_` is marked "not for use" outside the file that
// defines it (v1.0 N4). Nothing enforces the mark, so the editor's part is not
// to suggest such a name from another module or from the prelude until the
// user has typed the `_` themselves. A file's own names are always offered.
const markedName = name => /^_[A-Za-z0-9]/.test(name);

function completions(doc, pos) {
  const before = (doc.code[pos.line] || '').slice(0, pos.character);
  const match = before.match(/([A-Za-z_][\w']*(?:\.[A-Za-z_][\w']*)*)\.([\w']*)$/);
  const items = new Map();
  const add = (name, detail, documentation) => items.set(name, { label: name, kind: 3, detail, documentation });
  const offered = name => !markedName(name) || (match && match[2].startsWith('_'));
  if (match) {
    if (locallyBound(doc, match[1].split('.')[0], pos.line, before.length - match[0].length)) return [];
    for (const [name, entry] of qualifiedDeclarations(doc))
      if (name.startsWith(match[1] + '.' + match[2]) && offered(name.slice(match[1].length + 1))) add(name.slice(match[1].length + 1), entry.decl.detail, entry.decl.doc || '');
    const resolved = resolveQualifier(doc, match[1]);
    if (resolved) {
      const declarations = resolved.kind === 'module' ? resolved.doc.decls : resolved.decl.children || [];
      for (const d of declarations) if (d.name.startsWith(match[2]) && !items.has(d.name) && offered(d.name)) add(d.name, d.detail || d.name, d.doc || '');
      return [...items.values()];
    }
    for (const d of doc.decls) if (d.name.startsWith(match[1] + '.' + match[2])) add(d.name.slice(match[1].length + 1), d.detail, d.doc || '');
  } else {
    for (const d of doc.decls) add(d.name, d.detail || d.name, d.doc || '');
  }
  const active = compilerDiags.get(uriToPath(doc.uri))?.editor?.builtins || {};
  for (const name of new Set([...Object.keys(BUILTINS), ...Object.keys(active)])) {
    const b = builtinFor(doc.uri, name);
    if (!b || !/^[A-Za-z_]/.test(name)) continue;
    if (match) {
      const member = name.slice(match[1].length + 1);
      if (name.startsWith(match[1] + '.' + match[2]) && !items.has(member) && offered(member)) add(member, b.sig, b.doc);
    } else if (!items.has(name) && !markedName(name)) add(name, b.sig, b.doc);
  }
  return [...items.values()];
}

// ---------------------------------------------------------------------------
// dispatch
// ---------------------------------------------------------------------------

function openDoc(uri, text) {
  const a = analyze(uri, text);
  docs.set(uri, a); modulePathCache.clear();
  if (uriToPath(uri)) workspaceIndex.overlay(uriToPath(uri), text);
  for (const [openUri, doc] of docs) publishDiagnostics(openUri, doc);
}

function changedFiles(files, saved) {
  const affected = new Set();
  for (const file of files) {
    if (!file) continue;
    for (const root of saved ? checker.affected(file) : checker.invalidate(file)) affected.add(root);
    affected.add(file);
  }
  if (saved) for (const file of affected) if (docs.has(pathToUri(file))) checkDoc(pathToUri(file));
}

function resetChecks() {
  for (const uri of docs.keys()) dropCheck(uri);
  modCache.clear(); qualifiedCache.clear(); foreignCache.clear(); toolchains.clear();
  for (const [uri, doc] of docs) { publishDiagnostics(uri, doc); checkDoc(uri); }
}

let managerState = toolchains.managerState();
const managerPoll = setInterval(() => {
  const now = toolchains.managerState();
  if (now !== managerState) {
    managerState = now; toolchains.clear();
    remarkRunner.invalidate('Installed toolchain selection changed'); resetChecks();
  }
}, 1000);
managerPoll.unref();

// Keep SRS out of the native and Sol compiler queues. SRS checks are
// structural, including unsaved imports. Model exploration is explicit.
const srs = SRS.createService({
  index: workspaceIndex, types: TT, mods: TM,
  publish: (uri, diagnostics) => notifyOut('textDocument/publishDiagnostics', { uri, diagnostics }),
});

function handle(msg) {
  qualifiedCache.clear(); modulePathCache.clear(); tokenCache = new WeakMap();
  const { id, method, params } = msg;
  pendingPublish = new Set();
  try {
    const td = params?.textDocument;
    if (td && (srs.has(td.uri) || td.uri.endsWith('.srs') || td.languageId === 'srs')) {
      switch (method) {
        case 'textDocument/didOpen': return srs.update(td.uri, td.text);
        case 'textDocument/didChange':
          if (params.contentChanges.length) srs.update(td.uri, params.contentChanges.at(-1).text);
          return;
        case 'textDocument/didClose': return srs.update(td.uri, null);
        case 'textDocument/didSave': return srs.refresh();
        default: if (id !== undefined) reply(id, srs.request(method, params)); return;
      }
    }
    switch (method) {
      case 'initialize':
        moduleSettings = (params && params.initializationOptions) || {};
        rootPath = uriToPath((params && (params.rootUri || (params.workspaceFolders && params.workspaceFolders[0] && params.workspaceFolders[0].uri))) || '');
        workspaceRoots = (params.workspaceFolders || []).map(f => uriToPath(f.uri)).filter(Boolean);
        if (!workspaceRoots.length && rootPath) workspaceRoots = [rootPath];
        workspaceIndex.setRoots(workspaceRoots);
        reply(id, {
          capabilities: {
            workspaceSymbolProvider: true,
            workspace: { workspaceFolders: { supported: true, changeNotifications: true } },
            textDocumentSync: { openClose: true, change: 1, save: { includeText: false } },
            documentSymbolProvider: true,
            definitionProvider: true,
            declarationProvider: true,
            referencesProvider: true,
            hoverProvider: true,
            completionProvider: { triggerCharacters: ['.'] },
            semanticTokensProvider: {
              legend: { tokenTypes: TOKEN_TYPES, tokenModifiers: TOKEN_MODS },
              full: true,
            },
          },
          serverInfo: { name: 'fpr-ls', version: require('../package.json').version },
        });
        break;
      case 'initialized': break;
      case 'workspace/didChangeWorkspaceFolders': {
        const removed = new Set(params.event.removed.map(f => uriToPath(f.uri)));
        workspaceRoots = [...workspaceRoots.filter(r => !removed.has(r)), ...params.event.added.map(f => uriToPath(f.uri)).filter(Boolean)];
        rootPath = workspaceRoots[0] || '';
        workspaceIndex.setRoots(workspaceRoots); resetChecks(); break;
      }
      case 'workspace/didChangeConfiguration':
        remarkRunner.invalidate('Compiler configuration changed');
        moduleSettings = (params.settings && params.settings.fpr) || {};
        resetChecks();
        break;
      case 'textDocument/references': reply(id, []); break; // SRS handles its own scopes above
      case 'textDocument/completion': {
        const doc = docs.get(params.textDocument.uri);
        reply(id, doc ? completions(doc, params.position) : []);
        break;
      }
      case 'textDocument/didOpen':
        remarkRunner.invalidate('An editor buffer opened');
        openDoc(params.textDocument.uri, params.textDocument.text);
        changedFiles([uriToPath(params.textDocument.uri)], true);
        break;
      case 'textDocument/didSave':
        remarkRunner.invalidate('A source file was saved');
        modCache.clear(); qualifiedCache.clear(); foreignCache.clear();
        changedFiles([uriToPath(params.textDocument.uri)], true);
        break;
      case 'textDocument/didChange': {
        remarkRunner.invalidate('An editor buffer changed');
        changedFiles([uriToPath(params.textDocument.uri)], false);
        const changes = params.contentChanges;
        if (changes.length) openDoc(params.textDocument.uri, changes[changes.length - 1].text);
        break;
      }
      case 'textDocument/didClose':
        remarkRunner.invalidate('An editor buffer closed');
        docs.delete(params.textDocument.uri); modulePathCache.clear();
        workspaceIndex.overlay(uriToPath(params.textDocument.uri), null);
        changedFiles([uriToPath(params.textDocument.uri)], false);
        dropCheck(params.textDocument.uri);
        changedFiles([uriToPath(params.textDocument.uri)], true);
        for (const [uri, doc] of docs) publishDiagnostics(uri, doc);
        // what remains is only what another open file's check says about it
        republish(new Set([uriToPath(params.textDocument.uri)].filter(Boolean)));
        break;
      case 'workspace/didChangeWatchedFiles': {
        const changed = params.changes || [];
        const sources = changed.map(c => uriToPath(c.uri)).filter(Boolean);
        for (const file of sources) workspaceIndex.update(file);
        const files = sources.filter(file => !file.endsWith('.srs'));
        if (files.length !== sources.length) srs.refresh();
        if (!files.length) break;
        remarkRunner.invalidate('Workspace source files changed');
        modCache.clear(); qualifiedCache.clear(); foreignCache.clear(); toolchains.clear();
        if (files.some(f => ['fpr.toml', 'qos.toml', 'fpr-pkg.lock', '.fpr-entry'].includes(path.basename(f)))) resetChecks();
        else changedFiles(files, true);
        for (const [uri, doc] of docs) publishDiagnostics(uri, doc);
        break;
      }
      case 'fpr/toolchain': {
        const file = uriToPath(params && params.uri);
        if (!file) { replyErr(id, -32602, 'Open an FP-RISC or Sol file first'); break; }
        const context = compilerContext(file, moduleSettings, projectRoot(file, rootPath));
        reply(id, context.error ? { status: 'error', message: context.error } : {
          status: 'ok', compiler: context.compiler, moduleHome: context.home,
          modulePaths: context.modulePaths, checkArgs: context.settings.checkArgs || ['--system=posix'],
          selection: context.selected || null,
          override: !!(moduleSettings.home || moduleSettings.compilerPath || process.env.FPR_HOME),
        });
        break;
      }
      case 'fpr/optimizationRemarks': {
        const file = uriToPath(params && params.uri);
        if (!file || !docs.has(params.uri)) { replyErr(id, -32602, 'Open a saved native .fpr file first'); break; }
        remarkRunner.run(file).then(result => reply(id, result), e => replyErr(id, -32603, e.message));
        break;
      }
      case 'fpr/invalidateOptimizationRemarks':
        remarkRunner.invalidate('Workspace source files changed');
        break;
      case 'fpr/cancelOptimizationRemarks':
        remarkRunner.invalidate('Remark request cancelled');
        break;
      case 'workspace/symbol': {
        workspaceSymbols(params && params.query).then(result => reply(id, result), e => replyErr(id, -32603, e.message));
        break;
      }
      case 'textDocument/documentSymbol': {
        const doc = docs.get(params.textDocument.uri);
        reply(id, doc ? documentSymbols(doc) : []);
        break;
      }
      case 'textDocument/definition':
      case 'textDocument/declaration': {
        const doc = docs.get(params.textDocument.uri);
        reply(id, doc ? findDefinition(params.textDocument.uri, doc, params.position, method.endsWith('declaration')) : null);
        break;
      }
      case 'textDocument/semanticTokens/full': {
        const doc = docs.get(params.textDocument.uri);
        reply(id, doc ? semanticTokens(doc) : { data: [] });
        break;
      }
      case 'textDocument/hover': {
        const doc = docs.get(params.textDocument.uri);
        reply(id, doc ? hoverFor(params.textDocument.uri, doc, params.position) : null);
        break;
      }
      case 'shutdown': clearInterval(managerPoll); Promise.all([checker.dispose(), remarkRunner.dispose()]).then(() => reply(id, null), e => replyErr(id, -32603, e.message)); break;
      case 'exit': clearInterval(managerPoll); Promise.all([checker.dispose(), remarkRunner.dispose()]).finally(() => process.exit(0)); break;
      default:
        if (id !== undefined) replyErr(id, -32601, `method not found: ${method}`);
    }
  } catch (e) {
    if (id !== undefined) replyErr(id, -32603, String(e && e.stack || e));
  } finally {
    try { flushPublish(); } catch (e) { pendingPublish = null; console.error(`FP-RISC diagnostics: ${e && e.stack || e}`); }
  }
}

process.stdin.on('end', () => Promise.all([checker.dispose(), remarkRunner.dispose()]).finally(() => process.exit(0)));
