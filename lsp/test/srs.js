'use strict';
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { createMessageConnection, StreamMessageReader, StreamMessageWriter } = require('vscode-jsonrpc/node');
const { parse } = require('../server/srs-syntax');

const pkg = require('../package.json');
assert(pkg.activationEvents.includes('onLanguage:srs'));
assert(pkg.contributes.languages.find(l => l.id === 'srs').extensions.includes('.srs'));
const grammar = pkg.contributes.grammars.find(g => g.language === 'srs');
const syntax = require('../' + grammar.path);
assert.equal(syntax.scopeName, 'source.srs');
for (const entry of syntax.patterns) new RegExp(entry.match);
const tag = new RegExp(syntax.patterns.find(t => t.name === 'entity.name.tag.srs').match);
assert(tag.test('a --> b. [go]'));
assert(!tag.test('a = [x]. [x] --> [y].'));

const diagnostics = source => parse('model.srs', source).diagnostics;
for (const text of [
  'init = a. a --> [x]. [x] --> [y].',
  'init = init ready. init ready --> check ok. check ok --> import done. import done = done.',
  'init = a::b::[] (c d) s(1). check not a and b or c -> next d until e.',
  'X::Xs take = X. # a --> Z.\ninit = [0 4096] take.',
  'import "dir with #/file.srs".\ninit = [a (b c)].',
]) assert.deepEqual(diagnostics(text), [], text);
for (const [text, error] of [
  ['init = X.', /ground/], ['X --> Y.', /Unbound/], ['init = 4097.', /4096/],
  ['init = s.', /successor/], ['a = .', /term/], ['init = a::.', /term/],
  ['init = [a).', /delimiter/], ['init = a', /period/], ['check always (.', /formula/],
  ['check a b.', /Expected and/], ['check X.', /observation/], ['import "".', /module/],
]) assert.match(diagnostics(text)[0].message, error, text);

async function test() {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'srs lsp-')));
  const file = name => path.join(dir, name);
  const uri = name => pathToFileURL(file(name)).href;
  const write = (name, text) => fs.writeFileSync(file(name), text);
  const child = spawn(process.execPath, [path.join(__dirname, '../server/server.js')], { stdio: ['pipe','pipe','inherit'] });
  const rpc = createMessageConnection(new StreamMessageReader(child.stdout), new StreamMessageWriter(child.stdin));
  const reports = new Map();
  const open = (name, text) => rpc.sendNotification('textDocument/didOpen', {
    textDocument: { uri: uri(name), languageId: 'srs', version: 1, text },
  });
  const change = (name, text, version = 2) => rpc.sendNotification('textDocument/didChange', {
    textDocument: { uri: uri(name), version }, contentChanges: [{ text }],
  });
  const close = name => rpc.sendNotification('textDocument/didClose', { textDocument: { uri: uri(name) } });
  const request = (method, line = 0, character = 0, name = 'main.srs') => rpc.sendRequest('textDocument/' + method, {
    textDocument: { uri: uri(name) }, position: { line, character }, context: { includeDeclaration: true },
  });
  const symbols = query => rpc.sendRequest('workspace/symbol', { query });
  const watch = (name, type) => rpc.sendNotification('workspace/didChangeWatchedFiles', { changes: [{ uri: uri(name), type }] });
  const timer = setTimeout(() => child.kill(), 15000);
  try {
    rpc.onNotification('textDocument/publishDiagnostics', p => reports.set(p.uri, p.diagnostics));
    rpc.listen();
    const examples = path.resolve(__dirname, '../../examples/srs');
    for (const f of fs.readdirSync(examples).filter(s => s.endsWith('.srs'))) fs.copyFileSync(path.join(examples, f), file(f));
    write('lib 🙂.srs', 'x ready = true. [observe]');
    write('shared.srs', 'import "lib 🙂.srs".');
    const model = 'import shared. import "lib 🙂.srs".\nX idle --> X active. [wake]\nX active --> X idle. [sleep]\ninit = 1 idle.\ncheck always ready. [safe]';
    write('main.srs', model);
    const init = await rpc.sendRequest('initialize', { capabilities: {}, rootUri: uri(''), initializationOptions: { compilerPath: file('does-not-exist') } });
    await rpc.sendNotification('initialized', {});
    assert(init.capabilities.definitionProvider && init.capabilities.referencesProvider);
    for (const name of fs.readdirSync(examples).filter(s => s.endsWith('.srs'))) {
      await open(name, fs.readFileSync(file(name), 'utf8'));
      assert((await request('documentSymbol', 0, 0, name)).length);
      assert.deepEqual(reports.get(uri(name)), [], name);
      await close(name);
    }
    assert((await symbols('neverEaten')).some(s => s.location.uri === uri('river.srs')));
    await open('main.srs', model);
    const outline = await request('documentSymbol');
    assert.deepEqual(reports.get(uri('main.srs')), []);
    assert.deepEqual(outline.map(s => s.name), ['shared','lib 🙂.srs','wake','sleep','init','safe']);
    assert.equal((await request('definition', 0, 8)).uri, uri('shared.srs'));
    assert.equal((await request('declaration', 4, 14)).uri, uri('lib 🙂.srs'));
    assert.deepEqual((await request('definition', 1, 11)).range.start, { line: 1, character: 0 });
    assert.deepEqual((await request('references', 1, 11)).map(r => r.range.start.line), [1, 1]);
    assert.match((await request('hover', 4, 14)).contents.value, /x ready = true/);
    assert.match((await request('hover', 4, 7)).contents.value, /future/);
    assert((await request('completion', 1, 11)).some(i => i.label === 'X'));
    assert((await request('completion', 4, 13)).some(i => i.label === 'ready'));
    assert((await request('semanticTokens/full')).data.length > 10);
    assert((await symbols('wake')).some(s => s.location.uri === uri('main.srs')));
    await open('lib 🙂.srs', 'x ready = true. [observe]');
    assert((await request('references', 0, 3, 'lib 🙂.srs')).some(loc => loc.uri === uri('main.srs')));
    await change('lib 🙂.srs', 'x changed = true. [wake]');
    assert.equal(await request('definition', 4, 14), null);
    assert.match(reports.get(uri('main.srs'))[0].message, /Duplicate label/);
    await change('lib 🙂.srs', 'import main.', 3);
    await request('documentSymbol');
    assert.match(reports.get(uri('main.srs'))[0].message, /cycle/);
    await change('lib 🙂.srs', 'init = x.', 4);
    await request('documentSymbol');
    assert.match(reports.get(uri('main.srs'))[0].message, /Multiple initial/);
    await close('lib 🙂.srs');
    assert.equal((await request('definition', 4, 14)).uri, uri('lib 🙂.srs'));
    assert.deepEqual(reports.get(uri('main.srs')), []);
    fs.unlinkSync(file('lib 🙂.srs'));
    await watch('lib 🙂.srs', 3);
    await request('documentSymbol');
    assert.match(reports.get(uri('main.srs'))[0].message, /Cannot import/);
    write('lib 🙂.srs', 'x ready = false.');
    await watch('lib 🙂.srs', 1);
    assert.match((await request('hover', 4, 14)).contents.value, /false/);
    await change('main.srs', 'X a --> Y b. [broken]\ninit = x. # check');
    assert.equal((await symbols('wake')).length, 0);
    assert.equal(reports.get(uri('main.srs'))[0].range.start.character, 8);
    assert.deepEqual(await request('completion', 1, 15), []);
    await close('main.srs');
    await rpc.sendRequest('shutdown');
    await rpc.sendNotification('exit');
    console.log('SRS syntax, examples, navigation, overlays, diagnostics, import graph and stdio LSP passed');
  } finally {
    clearTimeout(timer);
    rpc.dispose();
    child.kill();
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
test().catch(e => { console.error(e); process.exitCode = 1; });
