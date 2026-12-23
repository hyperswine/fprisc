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
(async () => {
  await request('initialize', { rootUri: uri(temp), initializationOptions: { home } });

  // Both declaration forms, operations with mutation classes, handlers, coeffects.
  const lib = path.join(temp, 'lib.fpr');
  const libSource = [
    'profile base, effects.',
    'Process = Effect { run : String -> Int | txn, kill : Int -> Unit | irreversible }.',
    'effect Clock { now : Unit -> Int }.',
    'Config = Coeffect String.',
    'coeffect Limit : Int.',
  ].join('\n');
  fs.writeFileSync(lib, libSource);
  open(lib, libSource);
  const outline = await ask('documentSymbol', lib);
  const proc = outline.find(s => s.name === 'Process');
  assert(proc, 'new-form effect is in the outline');
  assert.deepEqual(names(proc.children), ['run', 'kill']);
  assert.match(proc.children[0].detail, /String -> Int \| txn/);
  assert.match(proc.children[1].detail, /\| irreversible/);
  assert.deepEqual(names(outline.find(s => s.name === 'Clock').children), ['now'], 'keyword-form effect');
  assert.match(outline.find(s => s.name === 'Config').detail, /Coeffect String/);
  assert(outline.some(s => s.name === 'Limit'), 'keyword-form coeffect');

  // Use sites: perform, handle with binders, with/get, contract clauses, and a cross-module qualifier.
  const app = path.join(temp, 'app.fpr');
  const appSource = [
    'profile base, effects.',
    'H = use "./lib".',
    'Process = Effect { run : String -> Int | txn }.',
    'step : String -> Int | effect Process .',
    'step c = perform Process.run c.',
    'remote : String -> Int | effect H.Process .',
    'remote c = perform H.Process.run c.',
    'main =',
    '  n = handle Process.run cmd -> exit (String.len cmd) in { step "ls" };',
    '  m = with "cfg" as H.Config in { String.len (get H.Config) };',
    '  print "{n} {m}".',
  ].join('\n');
  open(app, appSource);
  await ask('documentSymbol', app);
  const diags = diagnostics.get(uri(app)) || [];
  assert.deepEqual(diags.map(d => textAt(appSource, d)), [], 'effect words and handler binders are not unresolved names');
  const local = await ask('definition', app, 4, 26);
  assert.equal(local.range.start.line, 2, 'Process.run jumps to the local effect');
  const remote = await ask('definition', app, 6, 30);
  assert.equal(remote.uri, uri(lib), 'H.Process.run jumps into the imported module');
  assert.equal(remote.range.start.line, 1);
  const hover = await ask('hover', app, 6, 30);
  assert.match(hover.contents.value, /run/);
  assert.match(hover.contents.value, /\| txn/);
  assert.match((await ask('hover', app, 4, 10)).contents.value, /perform/i, 'keyword hover for perform');

  // Without the effects feature, get stays an ordinary (here unresolved) name.
  const plain = path.join(temp, 'plain.fpr');
  const plainSource = 'profile base.\nmain = get 1.';
  open(plain, plainSource);
  await ask('documentSymbol', plain);
  assert.deepEqual((diagnostics.get(uri(plain)) || []).map(d => textAt(plainSource, d)), ['get']);

  // Sol: >! immediate statements with stage children.
  const sol = path.join(temp, 'flow.sol');
  open(sol, '>! stage "build" { a = 1; b = 2 }.\n> print "done".');
  const solOutline = await ask('documentSymbol', sol);
  const now = solOutline.find(s => s.name.startsWith('>!'));
  assert(now, 'immediate statement in the outline');
  assert.deepEqual(names(now.children), ['stage "build"']);
  assert(solOutline.some(s => s.name.startsWith('> ')), 'transaction statement in the outline');

  console.log('effects: ok');
  clearTimeout(timer); srv.kill(); fs.rmSync(temp, { recursive: true, force: true });
})().catch(e => { console.error(e); clearTimeout(timer); srv.kill(); process.exitCode = 1; });
