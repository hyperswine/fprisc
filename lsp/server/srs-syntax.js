'use strict';

// Editor counterpart of sol-vm/SRS/Syntax.hs. Keep ranges in LSP UTF-16
// units, retain partial clauses for completion and recover at the next dot.
// We only need the binding sites and atom occurrences, never expanded Nats.
const identifier = /^\p{L}[\p{L}\p{N}_]*$/u;
const variable = /^\p{Lu}/u;
const lower = /^\p{Ll}/u;
const unary = new Set(['always', 'eventually', 'next', 'not']);
const binary = new Set(['until', 'and', 'or', '->']);
const isRule = t => t === '=' || t === '-->';
const span = (a, b) => ({ start: a.range.start, end: b.range.end });
const diagnostic = (token, message, severity = 1) => ({ range: token.range, severity, source: 'srs', message });

function scan(text) {
  const lines = text.split(/\r?\n/), tokens = [], comments = new Map();
  const re = /#[^\n]*|"[^"\n]*"?|-->|->|::|\p{L}[\p{L}\p{N}_]*|[0-9]+|\S/gu;
  for (const [line, source] of lines.entries()) {
    for (const m of source.matchAll(re)) {
      const word = m[0], character = m.index;
      if (word.startsWith('#')) { comments.set(line, character); break; }
      tokens.push({ word, range: { start: { line, character }, end: { line, character: character + word.length } } });
    }
  }
  return { lines, tokens, comments };
}

function parse(uri, text) {
  const doc = { uri, ...scan(text), clauses: [], diagnostics: [] };
  const { tokens, diagnostics } = doc;
  let start = 0;
  while (start < tokens.length) {
    let end = start;
    while (end < tokens.length && tokens[end].word !== '.') end++;
    const body = tokens.slice(start, end), dot = tokens[end];
    const first = tokens[start], op = body.findIndex(t => isRule(t.word));
    let kind = op < 0 ? 'incomplete' : body[op].word === '=' ? 'equation' : 'transition';
    // These three words can also start ordinary rewrite patterns.
    if (first.word === 'init' && op === 1 && body[op].word === '=') kind = 'init';
    if (first.word === 'import' && op < 0) kind = 'import';
    if (first.word === 'check' && op < 0) kind = 'check';
    let label;
    start = end + 1;
    if (dot && ['equation','transition','check'].includes(kind) &&
        tokens[start]?.word === '[' && tokens[start].range.start.line === dot.range.start.line &&
        identifier.test(tokens[start + 1]?.word || '') && tokens[start + 2]?.word === ']' &&
        !isRule(tokens[start + 3]?.word)) {
      label = tokens[start + 1];
      label.role = 'label';
      start += 3;
    }
    const last = tokens[Math.min(start, tokens.length) - 1];
    const clause = { kind, body, first, last, dot, label, op, vars: new Map(), range: span(first, last) };
    doc.clauses.push(clause);
    if (['init','check','import'].includes(kind)) first.role = 'keyword';
    const problem = (t, message) => diagnostics.push(diagnostic(t || dot || last, message));
    if (kind === 'import') {
      const name = body[1]?.word || '';
      if (body.length !== 2 || !(identifier.test(name) || /^"[^"]+"$/.test(name))) {
        problem(body[2] || body[1], 'Expected a module name or a quoted import path.');
      } else {
        clause.target = name.replace(/^"|"$/g, '');
        body[1].role = 'module';
      }
    } else if (kind === 'check') {
      checkFormula(body.slice(1), problem);
    } else if (body.length) {
      if (kind !== 'init') checkTerms(body.slice(0, op < 0 ? body.length : op), clause, true, problem);
      if (op < 0) {
        if (dot) problem(dot, 'Expected = or --> in a rewrite rule.');
      } else {
        checkTerms(body.slice(op + 1), clause, false, problem);
      }
    } else problem(dot, 'Expected a clause before the period.');
    if (!dot) problem(last, 'Expected a period at the end of the clause.');
  }
  return doc;
}

// Cons is right associative. Validation only needs to track whether another
// part is required, so long cons chains and nested terms use no recursion.
function checkTerms(tokens, clause, pattern, problem) {
  const stack = [];
  let previous;
  for (const t of tokens) {
    const w = t.word;
    if (previous?.word === 's' && w !== '(') problem(previous, 'Expected s(term) for a successor.');
    if (w === '(' || w === '[') {
      stack.push(t);
    } else if (w === ')' || w === ']') {
      if (stack.pop()?.word !== (w === ')' ? '(' : '[')) problem(t, 'Mismatched delimiter.');
      if (previous?.word === '(' || previous?.word === '::') problem(t, 'Expected a term.');
    } else if (w === '::') {
      if (!previous || ['(', '[', '::'].includes(previous.word)) problem(t, 'Expected a term before ::.');
    } else if (/^\d+$/.test(w)) {
      if (Number(w) > 4096) problem(t, 'Nat literal exceeds 4096.');
    } else if (variable.test(w)) {
      t.role = 'variable';
      if (clause.kind === 'init') problem(t, 'init must be ground. Remove variable ' + w + '.');
      else if (pattern && !clause.vars.has(w)) clause.vars.set(w, t);
      else if (!pattern && !clause.vars.has(w)) problem(t, 'Unbound on right: ' + w);
    } else if (lower.test(w) || w === '-') {
      t.role = w === 's' ? 'successor' : 'atom';
      if (pattern && !stack.length && t.role === 'atom') clause.head = t;
    } else problem(t, 'Expected a term.');
    previous = t;
  }
  if (!previous || previous.word === '::') problem(previous || clause.body[clause.op], 'Expected a term.');
  if (previous?.word === 's') problem(previous, 'Expected s(term) for a successor.');
  if (stack.length) problem(stack.at(-1), 'Unclosed term delimiter.');
}

// No need to construct a precedence tree to distinguish operators and APs.
function checkFormula(tokens, problem) {
  let operand = true;
  const stack = [];
  for (const t of tokens) {
    const w = t.word;
    if (operand) {
      if (w === '(') { stack.push(t); continue; }
      if (unary.has(w)) { t.role = 'keyword'; continue; }
      if (!lower.test(w) || binary.has(w) || w === 's') return problem(t, 'Expected an observation or temporal formula.');
      t.role = ['true', 'false'].includes(w) ? 'keyword' : 'observation';
      operand = false;
    } else if (w === ')' && stack.length) stack.pop();
    else if (binary.has(w)) { t.role = 'keyword'; operand = true; }
    else return problem(t, 'Expected and, or, until, -> or the end of a formula.');
  }
  if (operand) problem(tokens.at(-1), 'Expected an observation or temporal formula.');
  else if (stack.length) problem(stack.at(-1), 'Unclosed formula parenthesis.');
}

function outline(doc) {
  return doc.clauses.map(c => {
    const anchor = c.label || (c.kind === 'import' && c.body[1]) || c.head || c.first;
    const pattern = c.body.slice(0, c.op < 0 ? c.body.length : c.op).map(t => t.word).join(' ');
    const name = c.label?.word || c.target || (c.kind === 'init' ? 'init' : pattern) || c.first.word;
    return { name, kind: ({ import: 2, init: 14, check: 17, transition: 24 })[c.kind] || 12,
      detail: c.kind + (c.label ? ' · ' + pattern : ''), range: c.range, selectionRange: anchor.range, children: [] };
  });
}

module.exports = { parse, outline, diagnostic };
