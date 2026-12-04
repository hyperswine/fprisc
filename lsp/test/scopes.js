'use strict';
const assert = require('assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { pathToFileURL } = require('url');
const { spawn } = require('child_process');
const root = path.resolve(__dirname, '..');
const home = path.resolve(process.argv[2] || path.join(root, '..'));
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'fpr-lsp-'));
const srv = spawn(process.execPath, [path.join(root, 'server/server.js')]);
let buffer = Buffer.alloc(0), id = 0;
const pending = new Map();
const diagnostics = new Map();
const timer = setTimeout(() => { console.error('LSP test timed out'); srv.kill(); process.exitCode = 1; }, 15000);
srv.stdout.on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const end = buffer.indexOf('\r\n\r\n');
    if (end < 0) return;
    const length = +buffer.subarray(0, end).toString().match(/Content-Length: (\d+)/i)[1];
    if (buffer.length < end + 4 + length) return;
    const message = JSON.parse(buffer.subarray(end + 4, end + 4 + length));
    buffer = buffer.subarray(end + 4 + length);
    if (message.method === 'textDocument/publishDiagnostics') diagnostics.set(message.params.uri, message.params.diagnostics);
    const resolve = pending.get(message.id);
    if (resolve) { pending.delete(message.id); resolve(message); }
  }
});
function send(method, params, requestId) {
  const body = Buffer.from(JSON.stringify({ jsonrpc: '2.0', id: requestId, method, params }));
  srv.stdin.write(`Content-Length: ${body.length}\r\n\r\n`); srv.stdin.write(body);
}
async function request(method, params) {
  const result = await new Promise(resolve => { pending.set(++id, resolve); send(method, params, id); });
  assert(!result.error, JSON.stringify(result.error)); return result.result;
}
const uri = file => pathToFileURL(file).href;
function open(file, text) { send('textDocument/didOpen', { textDocument: { uri: uri(file), languageId: file.endsWith('.sol') ? 'sol' : 'fpr', version: 1, text } }); }
const ask = (method, file, line=0, character=0) => request('textDocument/' + method, { textDocument: { uri: uri(file) }, position: { line, character } });
const names = syms => syms.map(s => s.name);
const textAt = (source, d) => source.split('\n')[d.range.start.line].slice(d.range.start.character, d.range.end.character);
// Local scopes: every binding form colours as a local, resolves to its
// binder, and raises no unresolved-name hint.
(async () => {
  fs.writeFileSync(path.join(temp, 'hal.fpr'), 'Sys.shutdownBegin : Unit -> Unit .\nglInit : Int -> Int -> Int .\n');
  const caps = await request('initialize', { rootUri: uri(temp), initializationOptions: { home, checkArgs: ['--system=posix', '--foreign=hal.fpr'] } });
  send('initialized', {});
  const legend = caps.capabilities.semanticTokensProvider.legend.tokenTypes;
  async function tokensOf(file) {
    const data = (await ask('semanticTokens/full', file)).data;
    const tokens = new Map(); let line = 0, col = 0;
    for (let i = 0; i < data.length; i += 5) {
      line += data[i]; col = data[i] ? data[i + 1] : col + data[i + 1];
      tokens.set(`${line}:${col}`, legend[data[i + 3]]);
    }
    return tokens;
  }
  async function hints(file) {
    for (let i = 0; i < 100 && !diagnostics.has(uri(file)); i++) await new Promise(r => setTimeout(r, 20));
    return (diagnostics.get(uri(file)) || []).filter(d => d.code === 'unresolved-name');
  }
  // every occurrence of each word on a line has the given token type
  function expect(tokens, source, line, words, type, why) {
    const text = source.split('\n')[line];
    for (const word of words) {
      const hits = [...text.matchAll(new RegExp(`(?<![\\w'.])${word}(?![\\w'])`, 'g'))];
      assert(hits.length, `${word} is on line ${line + 1}`);
      for (const m of hits) assert.equal(tokens.get(`${line}:${m.index}`), type, `${why}: ${word} at ${line + 1}:${m.index}`);
    }
  }

  const source = [
    /* 0 */ 'qrFail : String -> List String -> String .',
    /* 1 */ 'qrFail root argv =',
    /* 2 */ '  ProcessResult status out err = qrRun root argv;',
    /* 3 */ '  if status != 0 then out + err else error "qr {argv} unexpectedly succeeded: {out}".',
    /* 4 */ 'pair p =',
    /* 5 */ '  (left, right) = p;',
    /* 6 */ '  first :: rest = left;',
    /* 7 */ '  { name, size } = right;',
    /* 8 */ '  whole as (a, b) = p;',
    /* 9 */ '  twice n | n > 0 = n + n; twice n | n <= 0 = 0;',
    /* 10 */ '  List.map (fn (k, v) -> k + v + twice first) rest + name + size + a + b + left + whole.',
    /* 11 */ 'arms x = case x of',
    /* 12 */ '    Ok (item, more) when item > 0 -> item + more',
    /* 13 */ '  | Err why | Ok why -> why.',
    /* 14 */ 'valueOf (k, v) = v.',
    /* 15 */ "primed' = 1.   other = primed'.",
    /* 16 */ 'bound : List a -> List a -> Int | work bound <= len xs + len ys .',
    /* 17 */ 'bound xs ys = 0.',
    /* 18 */ 'leak = status.',
    /* 19 */ 'ProcessResult = Type (ProcessResult Int String String).',
    /* 20 */ 'qrRun root argv = ProcessResult 0 root root.',
  ].join('\n');
  for (const ext of ['fpr', 'sol']) {
    const file = path.join(temp, 'scopes.' + ext);
    open(file, source);
    const tokens = await tokensOf(file);
    expect(tokens, source, 1, ['root', 'argv'], 'parameter', ext + ' clause parameters');
    expect(tokens, source, 2, ['status', 'out', 'err'], 'variable', ext + ' constructor pattern statement');
    expect(tokens, source, 2, ['root', 'argv'], 'parameter', ext + ' parameter uses');
    expect(tokens, source, 3, ['status', 'out', 'err'], 'variable', ext + ' statement bindings in the body');
    expect(tokens, source, 3, ['argv'], 'parameter', ext + ' names inside string interpolation');
    expect(tokens, source, 5, ['left', 'right'], 'variable', ext + ' tuple pattern');
    expect(tokens, source, 6, ['first', 'rest', 'left'], 'variable', ext + ' cons pattern');
    expect(tokens, source, 7, ['name', 'size'], 'variable', ext + ' record pattern');
    expect(tokens, source, 8, ['whole', 'a', 'b'], 'variable', ext + ' as pattern');
    expect(tokens, source, 9, ['twice'], 'function', ext + ' local function');
    expect(tokens, source, 9, ['n'], 'parameter', ext + ' guarded local function parameter');
    expect(tokens, source, 10, ['k', 'v'], 'parameter', ext + ' lambda pattern');
    expect(tokens, source, 10, ['twice'], 'function', ext + ' local function use');
    expect(tokens, source, 10, ['first', 'rest', 'name', 'size', 'a', 'b', 'left', 'whole'], 'variable', ext + ' uses after the statements');
    expect(tokens, source, 12, ['item', 'more'], 'variable', ext + ' case arm with a guard');
    expect(tokens, source, 13, ['why'], 'variable', ext + ' or-pattern');
    expect(tokens, source, 14, ['k', 'v'], 'parameter', ext + ' a function named like an Object method');
    expect(tokens, source, 16, ['xs', 'ys'], 'parameter', ext + ' a bound names the clause parameters');
    assert(!tokens.has(`18:${'leak = '.length}`), ext + ' locals do not leak to another declaration');
    const flagged = (await hints(file)).map(d => textAt(source, d));
    assert.deepEqual(flagged, ['status'], ext + ' only the leaked name is unresolved: ' + flagged.join(' '));
    // definition and hover go to the binder
    const def = await ask('definition', file, 3, 5);
    assert.deepEqual([def.range.start.line, def.range.start.character], [2, 16], ext + ' definition of a statement binding');
    const hover = (await ask('hover', file, 3, 5)).contents.value;
    assert(hover.includes('local binding') && hover.includes('line 3'), ext + ' hover of a statement binding: ' + hover);
    assert((await ask('hover', file, 10, source.split('\n')[10].indexOf('twice') + 1)).contents.value.includes('local function'), ext + ' hover of a local function');
  }

  // constructors and Core members through a module alias; Sol host primitives
  fs.writeFileSync(path.join(temp, 'shapes.fpr'), 'Shape = Type (Circle Int | Square Int).\narea s = 1.\n');
  const user = path.join(temp, 'user.fpr');
  const userSource = 'S = use "./shapes".\nO = use "std/option".\nmk n = S.Circle n.\nsome n = O.Some n.\n';
  open(user, userSource);
  const ut = await tokensOf(user);
  assert.equal(ut.get('2:9'), 'enumMember', 'a constructor through a module alias');
  assert.equal(ut.get('3:11'), 'enumMember', 'a Core constructor through std/option');
  assert.equal((await ask('definition', user, 2, 10)).uri, uri(path.join(temp, 'shapes.fpr')), 'definition of an imported constructor');
  assert.deepEqual(await hints(user), [], 'imported constructors are resolved');
  const script = path.join(temp, 'host.sol');
  open(script, 'text bytes = Utf8.decode bytes.\nget name = name.\nuse = get "x".\nidle m = (m, Cmd.None).\n');
  assert((await ask('hover', script, 0, 19)).contents.value.includes('Utf8.decode'), 'Sol host primitives have hovers');
  const st = await tokensOf(script);
  assert.equal(st.get('0:13'), 'namespace', 'a builtin namespace head');
  assert.equal(st.get('3:17'), 'enumMember', 'a builtin type\'s constructor through the type name');
  assert((await ask('hover', script, 3, 18)).contents.value.includes('Cmd = Type'), 'Cmd.None hovers as its type');
  assert.deepEqual(await hints(script), [], 'a definition may be named after an effect word');
  // a host's primitives, declared in the file a `--foreign=` check argument names
  const hosted = path.join(temp, 'hosted.fpr');
  const hostedSource = 'stop u = Sys.shutdownBegin u.\nstart u = glInit 1 2.\nwrong u = Sys.shutdownNever u.\n';
  open(hosted, hostedSource);
  assert.deepEqual((await hints(hosted)).map(d => textAt(hostedSource, d)), ['shutdownNever'], 'foreign declarations resolve');
  // a dotted name an imported module declares by signature alone is a global,
  // through any depth of imports
  fs.writeFileSync(path.join(temp, 'leaf.fpr'), 'Sys.pidOf : Int -> Int .\nPin.count : Unit -> Int .\nleaf n = Sys.pidOf n.\n');
  fs.writeFileSync(path.join(temp, 'mid.fpr'), 'L = use "./leaf".\nmid n = L.leaf n.\n');
  const top = path.join(temp, 'top.fpr');
  const topSource = 'M = use "./mid".\nowner n = Sys.pidOf (M.mid n) + Pin.count Unit.\nwrong n = Sys.pidNever n.\n';
  open(top, topSource);
  assert.deepEqual((await hints(top)).map(d => textAt(topSource, d)), ['pidNever'], 'globals declared by imported modules resolve');
  // a column-0 `else` continues its definition; a lambda binding may call
  // itself; `profile` and `stage` may be ordinary names
  const shapes = path.join(temp, 'layout.fpr');
  open(shapes, 'ping me p k = if k == 0 then\n  me\nelse\n  t = k - 1;\n  ping me p t.\nanonymous n = loop = (fn k -> if k == 0 then n else loop (k - 1)); loop 3.\n');
  assert.deepEqual(await hints(shapes), [], 'parameters reach past a column-0 else; a lambda binding sees itself');
  const words = path.join(temp, 'words.sol');
  open(words, 'profile sdk abi = case sdk of\n  names ->\n    stage = [abi];\n    out = case names of [a, b] -> a | other -> abi;\n    (stage, out).\nonFixture k = handle Elf.Host.tool argv -> argv | Elf.Host.isFile p -> p in { k Unit }.\n');
  assert.deepEqual((await hints(words)).map(d => d.message), ["Cannot resolve 'Elf' (best-effort source scan).", "Cannot resolve 'Elf' (best-effort source scan)."], 'profile and stage as names; a nested effect operation is not a builtin space');
  // a megabyte line answers at once: its names are left to the compiler
  const long = path.join(temp, 'long.fpr');
  open(long, 'unsafe base.\nmain = print "' + 'x'.repeat(2000000) + '".\nnext n = n + 1.\n');
  assert.deepEqual(await hints(long), [], 'a very long line does not stall the scan');
  console.log('scopes: local bindings, patterns, bounds and imported members PASS');
})().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => { clearTimeout(timer); srv.kill(); fs.rmSync(temp, { recursive: true, force: true }); });
