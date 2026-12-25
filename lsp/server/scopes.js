'use strict';

// Local scopes of one module, from a structural scan of its tokens. Not a
// typechecker: it follows the block grammar of compiler/Frontend/Parser.hs
// (blockItems, nameStmt, patStmt, caseE, lamParam, handleE, withE, stageE)
// closely enough to say where each local name is bound and how far it reaches.
//
//   clause parameters and guard binds      name p q | g <- e = ...
//   statement bindings, any pattern        Ctor a b = e;  (x, y) = e;  h :: t = e;
//   local functions and their parameters   go n acc = ...;
//   lambda parameters, patterns too        fn (a, b) x -> ...
//   case arms: or-patterns, `as`, `when`   A x | B x -> ...   p as q when c -> ...
//   handler arms                           handle E.op a b -> ... in { ... }
//   braced blocks                          with p as C in { x = 1; ... }
//   signatures                             (xs : List a | measure xs) -> ...
//
// It also notes what is not a name at all: record labels and field
// selections (properties) and type variables.
//
// The input is the `code` view of source-scan.js: comments cut, string text
// blanked, interpolated code kept. Positions are { line, col }.

const WORDS = new Set(['case', 'of', 'fn', 'use', 'Type', 'Sig', 'Struct', 'Layout', 'Effect', 'Coeffect', 'Record', 'Refine', 'if', 'then', 'else', 'and', 'or']);
const EFFECT_WORDS = new Set(['perform', 'forward', 'exit', 'handle', 'with', 'managed', 'as', 'in', 'get', 'stage']);
const FORMERS = new Set(['Type', 'Sig', 'Struct', 'Layout', 'Effect', 'Coeffect', 'Record', 'Refine']);
const CLASS_WORDS = new Set(['txn', 'deferred', 'observe', 'irreversible', 'compensable']);
const SPEC_WORDS = new Set(['len', 'max', 'min']);
const SIG_WORDS = new Set(['unsafe', 'measure', 'effect', 'coeffect', 'pure', 'trusted', 'work', 'alloc', 'live', 'size']);
// no prototype: a program may name a value `valueOf` or `constructor`
const OPEN = Object.assign(Object.create(null), { '(': ')', '[': ']', '{': '}' });
const CLOSE = new Set([')', ']', '}']);
const LOWER = /^[a-z_][\w']*$/;
const UPPER = /^_?[A-Z][\w']*$/; // a leading `_` marks a name, and does not change its kind

const LEX = new RegExp([
  "@[^\\s;,)\\]}]*",                                  // @path, @Codec
  "\\?\\?|\\?[a-z_][\\w']*",                          // holes
  "[A-Za-z_][\\w']*(?:\\.[A-Za-z_][\\w']*)*(?:\\.\\([-+*/%^!<>=&|:~]+\\)|\\.[-+*/%^<>=!&|~]+(?=\\s|$))?", // names, A.b.c, I32.+
  "\\.[a-z_][\\w']*(?:\\.[a-z_][\\w']*)*",            // (e).field
  "\\d[\\w']*(?:\\.\\d+)?(?:[eE][-+]?\\d+)?[df]?",    // numbers
  "->|<-|::|\\|>\\?|\\|>|==|!=|<=|>=|>>|>!",
  "[^\\s]",
].join('|'), 'g');

function tokenize(code, from, to) {
  const tokens = [];
  for (let line = from; line <= to; line++) {
    const text = code[line] || '';
    for (const m of text.matchAll(LEX)) {
      let v = m[0];
      // `open @/tmp/x.` ends the definition: the dot is not part of the path
      if (v[0] === '@' && v.length > 1 && v.endsWith('.')) {
        tokens.push({ v: v.slice(0, -1), line, col: m.index });
        tokens.push({ v: '.', line, col: m.index + v.length - 1 });
        continue;
      }
      tokens.push({ v, line, col: m.index });
    }
  }
  return tokens;
}

function scanScopes(doc) {
  const code = doc.code, effects = !!doc.effects;
  const bindings = [];           // { name, line, col, kind, from, to }
  const props = new Map();       // "line:col" -> length
  const typeParams = new Map();  // "line:col" -> length
  const specWords = new Map();   // "line:col" -> length: len, max, min in a bound
  // A bound names the parameters of the function's clauses:
  //   get : k -> Map k v -> v | work get <= len k + len m .     get k m = ...
  const refs = new Map();        // "line:col" -> the binding a bound's name means
  const boundUses = [];          // { fn, name, key }
  const firstClause = new Map(); // function name -> its first clause's parameters
  const isWord = v => WORDS.has(v) || (effects && EFFECT_WORDS.has(v));
  const plain = v => LOWER.test(v) && v !== '_' && !isWord(v);

  let T = [], END = { line: 0, col: 0 };
  const val = i => (i < T.length ? T[i].v : undefined);
  const pos = i => (i < T.length ? { line: T[i].line, col: T[i].col } : END);
  const mark = (map, t, skip, len) => map.set(`${t.line}:${t.col + (skip || 0)}`, len === undefined ? t.v.length : len);

  function bind(i, kind, from, to) {
    const b = { name: T[i].v, line: T[i].line, col: T[i].col, kind, from, to };
    bindings.push(b);
    return b;
  }
  // A dotted token with a lowercase head is a field selection: r.b.c
  function fields(t) {
    if (t.v[0] === '.') {
      let at = 1;
      for (const part of t.v.slice(1).split('.')) { mark(props, t, at, part.length); at += part.length + 1; }
      return;
    }
    const parts = t.v.split('.');
    if (parts.length < 2 || !/^[a-z_]/.test(parts[0])) return;
    let at = parts[0].length + 1;
    for (const part of parts.slice(1)) {
      if (LOWER.test(part)) mark(props, t, at, part.length);
      at += part.length + 1;
    }
  }

  // The lowercase names a pattern in T[a..b) binds. `(x : T)` binds x only;
  // `p as q` binds q; `when` and what follows it is not pattern.
  function binders(a, b) {
    const out = [];
    let typed = -1, depth = 0;
    for (let i = a; i < b; i++) {
      const v = T[i].v;
      if (OPEN[v]) { depth++; continue; }
      if (CLOSE.has(v)) { if (typed >= depth) typed = -1; depth--; continue; }
      if (typed !== -1) continue;
      if (v === ':' && depth > 0) { typed = depth; continue; }
      // `p as q` names the whole match q; a lone `as` (WCon n as -> ...) is
      // an ordinary variable
      if (v === 'when') continue;
      if (v === 'as') {
        const next = i + 1 < b ? T[i + 1].v : '';
        if (i > a && (LOWER.test(next) || next === '_')) continue;
        out.push(i);
        continue;
      }
      if (plain(v)) out.push(i);
    }
    return out;
  }

  const stops = new Set([')', ']', '}', ',', ';', '.', '|', 'of', 'then', 'else']);
  const atStop = i => i >= T.length || stops.has(T[i].v) || (effects && T[i].v === 'in');

  // The `=` of a statement that starts at i, or -1 if what starts there is
  // an expression. `f x | g = e;` is a guarded local clause, `A | B -> e` is
  // not a statement: after a bar, an arrow before the `=` settles it.
  function assignment(i) {
    let depth = 0, bar = false;
    for (let j = i; j < T.length; j++) {
      const v = T[j].v;
      if (!depth) {
        if (v === '=') return j;
        if (v === '|' && j > i) { bar = true; continue; }
        if (v === '->' || v === 'case' || v === 'if' || v === 'fn') return -1;
        if (bar && v === ',') continue;          // guard items
        // `stage = ProcessSpec ...;` binds a variable called stage
        if (stops.has(v) || (effects && val(j + 1) !== '=' && (v === 'in' || v === 'handle' || v === 'with' || v === 'stage' || v === 'perform'))) return -1;
        if (!bar && (v === '<-' || v === '"')) return -1;
      }
      if (OPEN[v]) depth++;
      else if (CLOSE.has(v)) { if (!depth) return -1; depth--; }
    }
    return -1;
  }

  // statements, then a final expression. `open` is the open-right-edge form
  // (case arms, lambda bodies, else): it leaves a `;` after its expression
  // to the block around it.
  function block(i, open) {
    const pending = [];
    for (;;) {
      const eq = i < T.length ? assignment(i) : -1;
      if (eq < 0) {
        i = expr(i);
        if (!open && val(i) === ';') { i++; continue; }
        break;
      }
      i = statement(i, eq, pending);
      if (val(i) !== ';') break;
      i++;
      for (const b of pending) if (!b.from) b.from = pos(i);
    }
    const end = pos(i);
    for (const b of pending) { if (!b.from) b.from = end; b.to = end; }
    return i;
  }

  function statement(i, eq, pending) {
    let bar = eq;
    for (let j = i, depth = 0; j < eq; j++) {
      const v = T[j].v;
      if (OPEN[v]) depth++; else if (CLOSE.has(v)) depth--;
      else if (!depth && v === '|') { bar = j; break; }
    }
    // `get name = ...;` defines a local function called get: at the head of
    // a binding an effect word is a name
    const headName = v => plain(v) || (LOWER.test(v) && EFFECT_WORDS.has(v) && !WORDS.has(v));
    let named = bar > i && headName(T[i].v);
    for (let j = i + 1; j < bar && named; j++) named = plain(T[j].v);
    const body = pos(eq + 1);
    const inner = [];
    if (named && bar - i > 1) {
      // a local function: visible in its own body, and after the statement
      pending.push(bind(i, 'function', pos(i), null));
      for (let j = i + 1; j < bar; j++) inner.push(bind(j, 'parameter', pos(i), null));
    } else if (named) {
      // `loop = (fn k -> ... loop (k - 1) ...);` may call itself
      const lambda = val(eq + 1) === 'fn' || (val(eq + 1) === '(' && val(eq + 2) === 'fn');
      pending.push(bind(i, 'variable', lambda ? pos(i) : null, null));
    } else {
      for (const j of binders(i, bar)) pending.push(bind(j, 'variable', null, null));
      for (let j = i; j < bar; j++) fields(T[j]);
    }
    if (bar < eq) guards(bar + 1, eq, inner, body);
    const end = expr(eq + 1);
    for (const b of inner) b.to = pos(end);
    return end;
  }

  // guard items between a bar and the `=`: `p <- e` binds p for the body
  function guards(a, b, inner, body) {
    let start = a, depth = 0;
    const item = (from, to) => {
      for (let j = from, d = 0; j < to; j++) {
        const v = T[j].v;
        if (OPEN[v]) d++; else if (CLOSE.has(v)) d--;
        else if (!d && v === '<-') { for (const k of binders(from, j)) inner.push(bind(k, 'variable', body, null)); break; }
      }
    };
    for (let j = a; j < b; j++) {
      const v = T[j].v;
      if (OPEN[v]) depth++; else if (CLOSE.has(v)) depth--;
      else if (!depth && v === ',') { item(start, j); start = j + 1; }
    }
    item(start, b);
    const saved = T; T = T.slice(0, b);
    for (let j = a; j < b;) { const next = expr(j); j = next > j ? next : j + 1; }
    T = saved;
  }

  function braced(i) {            // at `{` of a block
    i = block(i + 1, false);
    while (i < T.length && val(i) !== '}') i++;
    return i < T.length ? i + 1 : i;
  }

  // { a = e, b = e }   { r | a = e, p.q = e }   { a, b }
  function record(i) {
    i++;
    for (;;) {
      if (i >= T.length) return i;
      const v = val(i);
      if (v === '}') return i + 1;
      if (v === ',' || v === '|' || v === ';') { i++; continue; }
      if (val(i + 1) === '=' || val(i + 1) === ':') {
        const t = T[i];
        if (LOWER.test(t.v)) mark(props, t);
        else if (/^[a-z_]/.test(t.v)) { const parts = t.v.split('.'); let at = 0; for (const p of parts) { mark(props, t, at, p.length); at += p.length + 1; } }
        i += 2;
        if (val(i - 1) === ':') { i = typeExpr(i, true); continue; }
      }
      const next = expr(i);
      i = next > i ? next : i + 1;
    }
  }

  function group(i) {             // at ( or [
    const end = OPEN[val(i)];
    i++;
    while (i < T.length && val(i) !== end) {
      const next = block(i, false);
      i = next > i ? next : i + 1;
    }
    return i < T.length ? i + 1 : i;
  }

  // pattern tokens up to a depth-0 arrow; -1 if this is no arm
  function armArrow(i) {
    for (let j = i, depth = 0; j < T.length; j++) {
      const v = T[j].v;
      if (!depth && v === '->') return j;
      if (!depth && (v === ';' || v === '=' || v === '.' || v === 'of' || v === 'then' || v === 'else')) return -1;
      if (OPEN[v]) depth++;
      else if (CLOSE.has(v)) { if (!depth) return -1; depth--; }
    }
    return -1;
  }

  function arm(i, kind) {
    const arrow = armArrow(i);
    if (arrow < 0) return -1;
    let pat = arrow;
    for (let j = i, depth = 0; j < arrow; j++) {
      const v = T[j].v;
      if (OPEN[v]) depth++; else if (CLOSE.has(v)) depth--;
      else if (!depth && v === 'when') { pat = j; break; }
    }
    const from = pos(pat === arrow ? arrow + 1 : pat + 1);
    const own = binders(i, pat).map(j => bind(j, kind, from, null));
    for (let j = i; j < pat; j++) fields(T[j]);
    if (pat < arrow) {
      const saved = T; T = T.slice(0, arrow);
      for (let j = pat + 1; j < arrow;) { const next = expr(j); j = next > j ? next : j + 1; }
      T = saved;
    }
    const end = block(arrow + 1, true);
    for (const b of own) b.to = pos(end);
    return end;
  }

  function expr(i) {
    while (!atStop(i)) {
      const t = T[i], v = t.v;
      if (v === 'case') {
        i = expr(i + 1);
        if (val(i) !== 'of') continue;
        i++;
        for (;;) {
          const end = arm(i, 'variable');
          if (end < 0) break;
          i = end;
          if (val(i) !== '|') break;
          i++;
        }
        continue;
      }
      if (v === 'if') {
        i = expr(i + 1);
        if (val(i) === 'then') i = block(i + 1, true);
        if (val(i) === 'else') i = block(i + 1, true);
        continue;
      }
      if (v === 'fn') {
        const end = arm(i + 1, 'parameter');
        i = end < 0 ? i + 1 : end;
        continue;
      }
      if (effects && v === 'handle') {
        i++;
        for (;;) {
          // E.op p q -> body: the operation is not a binder
          const end = arm(i + 1, 'parameter');
          if (end < 0) break;
          i = end;
          if (val(i) !== '|') break;
          i++;
        }
        if (val(i) === 'in') i = val(i + 1) === '{' ? braced(i + 1) : expr(i + 1);
        continue;
      }
      if (effects && v === 'with') {
        i = expr(i + 1);
        if (val(i) === 'in') i = val(i + 1) === '{' ? braced(i + 1) : expr(i + 1);
        continue;
      }
      if (effects && v === 'stage') {
        let j = i + 1;
        while (j < T.length && j < i + 8 && val(j) !== '{' && !atStop(j)) j++;
        if (val(j) === '{') { i = braced(j); continue; }
        i++;
        continue;
      }
      if (v === '{') { i = record(i); continue; }
      if (v === '(' || v === '[') { i = group(i); continue; }
      fields(t);
      i++;
    }
    return i;
  }

  // A type: lowercase names are type variables, `label :` is a field.
  // Stops at a depth-0 stop when `inRecord`, else runs to the end.
  function typeExpr(i, inRecord) {
    let depth = 0;
    for (; i < T.length; i++) {
      const t = T[i], v = t.v;
      if (OPEN[v]) { depth++; continue; }
      if (CLOSE.has(v)) { if (!depth) return i; depth--; continue; }
      if (inRecord && !depth && (v === ',' || v === '|')) return i;
      if (v === 'compensable' && val(i + 1) === '(') { while (i < T.length && val(i) !== ')') i++; continue; }
      if (LOWER.test(v) && v !== '_') {
        if (val(i + 1) === ':') mark(props, t);
        else if (!WORDS.has(v) && !CLASS_WORDS.has(v)) mark(typeParams, t);
      }
    }
    return i;
  }

  // name : (xs : List a | measure xs) -> { f : T | r } -> b | effect e | work name <= n .
  function signature(i) {
    const start = pos(0);
    const labels = [], uses = [];
    // state per nesting level: 'type', 'pred' (a predicate or bound: names
    // are uses), 'row' (effect and coeffect names: variables)
    const stack = ['type'];
    for (; i < T.length; i++) {
      const t = T[i], v = t.v, state = stack[stack.length - 1];
      if (v === '.' && stack.length === 1) break;
      if (OPEN[v]) {
        stack.push(v === '{' ? 'record' : state === 'pred' ? 'pred' : 'type');
        if (v === '(' && plain(val(i + 1)) && val(i + 2) === ':') { labels.push(bind(i + 1, 'parameter', start, null)); i += 2; }
        continue;
      }
      if (CLOSE.has(v)) { if (stack.length > 1) stack.pop(); continue; }
      if (v === '|') {
        if (state === 'record') continue;
        const next = val(i + 1);
        stack[stack.length - 1] = next === 'effect' || next === 'coeffect' ? 'row' : 'pred';
        continue;
      }
      if (!LOWER.test(v) || v === '_') { fields(t); continue; }
      if (state === 'record') {
        if (val(i + 1) === ':') mark(props, t); else mark(typeParams, t);
      } else if (state === 'type') {
        if (!SIG_WORDS.has(v) && !WORDS.has(v)) mark(typeParams, t);
      } else if (state === 'row') {
        if (!SIG_WORDS.has(v)) mark(typeParams, t);
      } else if (SPEC_WORDS.has(v)) {
        mark(specWords, t);
      } else if (!SIG_WORDS.has(v) && !isWord(v)) {
        uses.push({ fn: T[0].v, name: v, key: `${t.line}:${t.col}` });
      }
    }
    const end = END;
    for (const b of labels) b.to = end;
    for (const u of uses) if (!labels.some(b => b.name === u.name)) boundUses.push(u);
    return i;
  }

  // T a b = Type (A a | B { x : Int }).   N = Sig { f : a -> b }.   P = Record { x : Int }.
  function typeDecl(eq, former) {
    for (let j = 1; j < eq; j++) if (LOWER.test(T[j].v)) mark(typeParams, T[j]);
    if (former === 'Struct') {
      let j = eq + 1;
      while (j < T.length && val(j) !== '{') j++;
      if (j < T.length) record(j);
      return;
    }
    typeExpr(eq + 1, false);
  }

  function clause(i) {
    // head: name, patterns, guards
    let eq = -1, bar = -1;
    for (let j = i, depth = 0; j < T.length; j++) {
      const v = T[j].v;
      if (OPEN[v]) depth++;
      else if (CLOSE.has(v)) depth--;
      else if (!depth && v === '=') { eq = j; break; }
      else if (!depth && v === '|' && bar < 0) bar = j;
      else if (!depth && v === '.') break;
    }
    if (eq < 0) return T.length;
    const headEnd = bar < 0 ? eq : bar;
    const start = pos(i);
    const own = binders(i + 1, headEnd).map(j => bind(j, 'parameter', start, null));
    if (i === 0 && !firstClause.has(T[0].v)) firstClause.set(T[0].v, own);
    for (let j = i + 1; j < headEnd; j++) fields(T[j]);
    if (bar >= 0) guards(bar + 1, eq, own, pos(bar + 1));
    let body = eq + 1;
    if (val(body) === '>' || val(body) === '>!') body++;   // x = > e.
    const end = block(body, false);
    for (const b of own) b.to = pos(end);
    return end;
  }

  function unit(from, to) {
    T = tokenize(code, from, to);
    if (!T.length) return;
    const last = T[T.length - 1];
    END = { line: last.line, col: last.col + last.v.length };
    const head = T[0].v;
    if (head === '>' || head === '>!') { block(1, false); return; }
    // `profile sol.` is a directive; `profile sdk abi = ...` defines a function
    if (/^(?:profile|deprecated)$/.test(head) && !T.some(t => t.v === '=' || t.v === ':')) return;
    if (head === 'unsafe' && /^(?:program|module|base|builtin|extbase|sol)$/.test(val(1) || '')) return;
    if ((head === 'effect' || head === 'coeffect') && UPPER.test(val(1) || '')) { typeExpr(2, false); return; }
    if (val(1) === ':') { signature(2); return; }
    let i = 0;
    while (i < T.length) {
      let eq = -1;
      for (let j = i, depth = 0; j < T.length; j++) {
        const v = T[j].v;
        if (OPEN[v]) depth++; else if (CLOSE.has(v)) depth--;
        else if (!depth && v === '=') { eq = j; break; }
        else if (!depth && v === '.') break;
      }
      if (eq < 0) return;
      const after = val(eq + 1);
      if (i === 0 && FORMERS.has(after)) { typeDecl(eq, after); return; }
      if (i === 0 && UPPER.test(head) && eq === 1 && after === '{') { typeDecl(eq, 'Record'); return; }
      if (after === 'use') {
        i = eq + 2;
        while (i < T.length && val(i) !== '.') i++;
      } else {
        i = clause(i);
        while (i < T.length && val(i) !== '.') i++;
      }
      i++;     // several definitions may share a line: a = 1.  b = 2.
    }
  }

  const starts = [];
  for (let i = 0; i < code.length; i++)
    // a line that opens with `else`, `then`, `of`, `in`, `and` or `or` continues
    // the definition above it, at whatever column it stands
    if (!(doc.inString && doc.inString[i]) && /^[A-Za-z_>]/.test(doc.lines[i] || '')
        && !/^(?:else|then|of|in|and|or)\b/.test(doc.lines[i])) starts.push(i);
  starts.push(code.length);
  for (let s = 0; s + 1 < starts.length; s++) {
    try { unit(starts[s], starts[s + 1] - 1); } catch (e) { /* one unit's scan never costs the others */ }
  }

  const byName = new Map();
  for (const b of bindings) {
    if (!b.from || !b.to) continue;
    if (!byName.has(b.name)) byName.set(b.name, []);
    byName.get(b.name).push(b);
  }
  const before = (a, b) => a.line < b.line || (a.line === b.line && a.col < b.col);

  // The binding `name` at this position refers to: { binding, declaration }.
  for (const u of boundUses) {
    const b = (firstClause.get(u.fn) || []).find(x => x.name === u.name);
    if (b) refs.set(u.key, b);
  }
  function lookup(name, line, col) {
    const ref = refs.get(`${line}:${col}`);
    if (ref && ref.name === name) return { binding: ref, declaration: false };
    const list = byName.get(name);
    if (!list) return null;
    const at = { line, col };
    let best = null;
    for (const b of list) {
      if (b.line === line && b.col === col) return { binding: b, declaration: true };
      if (before(at, b.from) || !before(at, b.to)) continue;
      // innermost: the scope that opened last
      if (!best || !before(b.from, best.from)) best = b;
    }
    return best ? { binding: best, declaration: false } : null;
  }
  // every site of a binding: its declaration and its uses (for highlights)
  return { lookup, props, typeParams, specWords, bindings };
}

module.exports = { scanScopes, tokenize };
