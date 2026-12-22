'use strict';

const fs = require('fs');
const path = require('path');
const { fileURLToPath, pathToFileURL } = require('url');
const { parse, outline, diagnostic } = require('./srs-syntax');

const help = {
  import: 'Include a model relative to this file. Shared imports contribute clauses only once.',
  init: 'The single ground initial state of the expanded model.',
  check: 'A temporal property of paths from the initial state.',
  always: 'The formula holds now and at every future state.',
  eventually: 'The formula holds now or at a later state.',
  next: 'The formula holds in the next state.',
  until: 'The right formula eventually holds. The left holds until then.',
  not: 'Logical negation.', and: 'Both formulas hold.', or: 'At least one formula holds.',
  true: 'Boolean truth.', false: 'Boolean falsehood.', '->': 'Logical implication.',
  '=': 'Normalize a matching term using this equation.',
  '-->': 'A possible transition from a matching whole state.',
  '::': 'List cons. Binds more tightly than juxtaposition.',
  s: 'Natural successor. Write s(X) for one more than X.',
  Nat: 'Built-in equations for natural subtraction, saturating at zero.',
};
const temporal = ['always', 'eventually', 'next', 'not', 'and', 'or', 'until', 'true', 'false'];
const location = (doc, t) => ({ uri: doc.uri, range: t.range });
const zero = { line: 0, character: 0 };
const before = (a, b) => a.line < b.line || (a.line === b.line && a.character <= b.character);
const contains = (range, pos) => before(range.start, pos) && before(pos, range.end);
const code = c => c.body.map(t => t.word).join(' ') + '.';
const canonical = file => { try { return fs.realpathSync(file); } catch { return path.resolve(file); } };
const targetFile = (file, name) => canonical(path.resolve(path.dirname(file), path.extname(name) ? name : name + '.srs'));

function workspaceDecls(uri, text) {
  return outline(parse(uri, text)).map(({ name, kind, selectionRange: range }) =>
    ({ name, kind, range, line: range.start.line, col: range.start.character }));
}

// Rebuild the small model graph when a source changes. Unsaved buffers take
// precedence over disk, including for transitive imports and import cycles.
function expand(root, buffers, disk) {
  const docs = new Map(), active = new Set(), labels = new Set(), imports = new Map();
  const errors = [...root.diagnostics], heads = new Map();
  let initial = false, nat = false;
  function visit(file, doc, via) {
    active.add(file);
    docs.set(file, doc);
    for (const c of doc.clauses) {
      const error = (t, message) => errors.push(diagnostic(via || t, via ? path.basename(file) + ': ' + message : message));
      if (c.label) {
        if (labels.has(c.label.word)) error(c.label, 'Duplicate label ' + c.label.word + '.');
        labels.add(c.label.word);
      }
      if (c.kind === 'init') {
        if (initial) error(c.first, 'Multiple initial states.');
        initial = true;
      }
      if (c.head) {
        if (!heads.has(c.head.word)) heads.set(c.head.word, []);
        heads.get(c.head.word).push({ doc, clause: c });
      }
      if (!c.target) continue;
      if (c.target === 'Nat') { nat = true; continue; }
      const dest = targetFile(file, c.target), t = c.body[1];
      if (active.has(dest)) { error(t, 'Import cycle through ' + c.target + '.'); continue; }
      if (docs.has(dest)) { imports.set(t, docs.get(dest)); continue; }
      if (active.size >= 64 || docs.size >= 256) { error(t, 'Editor import limit reached.'); continue; }
      let child = buffers.get(dest) || disk.entries.get(dest);
      if (!child) {
        try {
          const st = fs.statSync(dest);
          if (!st.isFile() || st.size > 1024 * 1024) throw new Error('expected a regular file up to 1 MiB');
          if (disk.bytes + st.size > 4 * 1024 * 1024) throw new Error('editor import size limit reached');
          child = parse(pathToFileURL(dest).href, fs.readFileSync(dest, 'utf8'));
          disk.bytes += st.size;
          disk.entries.set(dest, child);
        } catch (e) { error(t, 'Cannot import ' + c.target + ' (' + (e.code || e.message) + ').'); continue; }
      }
      imports.set(t, child);
      const issue = child.diagnostics[0];
      if (issue) error(t, c.target + ':' + (issue.range.start.line + 1) + ' ' + issue.message);
      visit(dest, child, via || t);
    }
    active.delete(file);
  }
  visit(canonical(fileURLToPath(root.uri)), root);
  // Equation libraries such as bool.srs deliberately have no initial state.
  const runnable = root.clauses.find(c => c.kind === 'check' || c.kind === 'transition');
  if (!initial && runnable && !errors.length)
    errors.push(diagnostic(runnable.first, 'Missing init for a standalone model. An importing model can supply it.', 3));
  return { root, docs, imports, heads, errors, nat };
}

function symbolAt(model, pos) {
  const c = model.root.clauses.find(c => contains(c.range, pos));
  if (!c) return {};
  const tokens = c.label ? [...c.body, c.label] : c.body;
  const t = tokens.find(t => contains(t.range, pos) && t.range.end.character > pos.character)
    || tokens.find(t => contains(t.range, pos));
  return { c, t };
}

function definitions(model, c, t) {
  if (!t) return [];
  if (t.role === 'module') {
    const doc = model.imports.get(t);
    return doc ? [{ uri: doc.uri, range: { start: zero, end: zero } }] : [];
  }
  if (t.role === 'variable') {
    const binding = c.vars.get(t.word);
    return binding ? [location(model.root, binding)] : [];
  }
  if (t.role === 'label') return [location(model.root, t)];
  if (!['atom','observation'].includes(t.role)) return [];
  return (model.heads.get(t.word) || []).map(({ doc, clause }) => location(doc, clause.head));
}

function references(model, models, c, t, includeDeclaration) {
  if (!t) return [];
  if (t.role === 'variable') return c.body.filter(x => x.role === 'variable' && x.word === t.word &&
    (includeDeclaration || x !== c.vars.get(t.word))).map(x => location(model.root, x));
  if (!['atom', 'observation'].includes(t.role)) return [];
  // Starting in a library should also find uses in its open importers,
  // without matching unrelated models that happen to use the same atom.
  const related = new Map(model.docs);
  const origin = canonical(fileURLToPath(model.root.uri));
  for (const parent of models.values()) if (parent.docs.has(origin)) {
    for (const [file, doc] of parent.docs) related.set(file, doc);
  }
  const found = [];
  for (const doc of related.values()) for (const clause of doc.clauses) {
    for (const x of clause.body) if (x.word === t.word && ['atom','observation'].includes(x.role) &&
      (includeDeclaration || x !== clause.head)) found.push(location(doc, x));
  }
  return found;
}

function hover(model, c, t) {
  if (!t) return null;
  let value;
  if (t.role === 'module') value = c.target === 'Nat' ? help.Nat : model.imports.get(t)?.uri;
  else if (t.role === 'variable') value = c.vars.has(t.word)
    ? 'Pattern variable ' + t.word + ' · bound in this ' + c.kind + ' on line ' + (c.vars.get(t.word).range.start.line + 1)
    : 'Unbound variable ' + t.word;
  else if (t.role === 'label') value = c.kind + ' [' + t.word + ']\n' + code(c);
  else if (t.word === '-' && model.nat) value = help.Nat;
  else if (t.role === 'atom' || t.role === 'observation') {
    const matches = model.heads.get(t.word) || [];
    value = (t.role === 'observation' ? 'Observation ' : 'Symbol ') + t.word;
    for (const { clause } of matches.slice(0, 6)) value += '\n' + code(clause);
    if (matches.length > 6) value += '\n… ' + (matches.length - 6) + ' more';
  } else if (Object.hasOwn(help, t.word)) value = help[t.word];
  return value ? { range: t.range, contents: { kind: 'plaintext', value } } : null;
}

function completions(model, pos) {
  const { root, docs, heads } = model;
  if (root.comments.get(pos.line) <= pos.character) return [];
  const c = root.clauses.find(c => before(c.range.start, pos) && (!c.dot || before(pos, c.dot.range.start)));
  const items = new Map();
  const add = (label, kind, detail) => items.set(label, { label, kind, detail });
  const keywords = words => words.forEach(w => add(w, 14, help[w]));
  if (c?.kind === 'import') {
    add('Nat', 9, help.Nat);
    const file = fileURLToPath(root.uri);
    try {
      for (const entry of fs.readdirSync(path.dirname(file), { withFileTypes: true })) {
        if (entry.isFile() && entry.name !== path.basename(file) && /^[a-zA-Z]\w*\.srs$/.test(entry.name))
          add(entry.name.slice(0, -4), 9, entry.name);
      }
    } catch { /* An unsaved new directory can still import Nat. */ }
  } else if (c?.kind === 'check') {
    keywords(temporal);
    for (const [word, entries] of heads) {
      if (word === '-' || temporal.includes(word)) continue;
      if (entries.some(x => x.clause.kind === 'equation')) add(word, 10, 'Observation equation');
    }
  } else {
    if (!c || c.kind === 'incomplete') keywords(['import', 'init', 'check']);
    for (const doc of docs.values()) for (const token of doc.tokens) {
      if (token.role === 'atom' && !items.has(token.word)) add(token.word, 21, 'Model symbol');
    }
    if (c) for (const name of c.vars.keys()) add(name, 6, 'Pattern variable');
    add('s', 3, help.s);
  }
  return [...items.values()];
}

function semanticTokens(doc, types, mods) {
  let line = 0, column = 0;
  const data = [];
  for (const c of doc.clauses) for (const t of c.label ? [...c.body, c.label] : c.body) {
    const type = t === c.head ? types.function : ({
      label: types.property, module: types.namespace, variable: types.parameter,
      observation: types.function, atom: types.enumMember, successor: types.function,
    })[t.role];
    if (type === undefined) continue;
    const p = t.range.start;
    const declaration = t === c.head || t === c.label || t === c.vars.get(t.word);
    data.push(p.line - line, p.line === line ? p.character - column : p.character, t.word.length, type,
      declaration ? mods.declaration : t.role === 'successor' ? mods.defaultLibrary : 0);
    line = p.line; column = p.character;
  }
  return { data };
}

function createService({ publish, index, types, mods }) {
  const open = new Map(), models = new Map();
  function refresh() {
    const buffers = new Map(), disk = { entries: new Map(), bytes: 0 };
    for (const doc of open.values()) buffers.set(canonical(fileURLToPath(doc.uri)), doc);
    for (const [uri, doc] of open) {
      const model = expand(doc, buffers, disk);
      models.set(uri, model);
      publish(uri, model.errors);
    }
  }
  function update(uri, text) {
    if (text === null) {
      open.delete(uri); models.delete(uri); publish(uri, []);
    } else open.set(uri, parse(uri, text));
    index.overlay(fileURLToPath(uri), text);
    refresh();
  }
  function request(method, params) {
    const model = models.get(params.textDocument.uri);
    if (!model) return null;
    if (method === 'textDocument/documentSymbol') return outline(model.root);
    if (method === 'textDocument/semanticTokens/full') return semanticTokens(model.root, types, mods);
    if (method === 'textDocument/completion') return completions(model, params.position);
    const { c, t } = symbolAt(model, params.position);
    switch (method) {
      case 'textDocument/hover': return hover(model, c, t);
      case 'textDocument/definition':
      case 'textDocument/declaration': {
        const results = definitions(model, c, t);
        return results.length > 1 ? results : results[0] || null;
      }
      case 'textDocument/references': return references(model, models, c, t, params.context?.includeDeclaration);
      default: return null;
    }
  }
  return { update, refresh, request, has: uri => open.has(uri) };
}

module.exports = { createService, workspaceDecls };
