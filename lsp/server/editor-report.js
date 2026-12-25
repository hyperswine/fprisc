'use strict';
// The compiler owns diagnostics/types and the list of consumed sources. Refuse
// stale/unknown reports; never infer types from editor heuristics.
const path = require('path');
const { imports, pinBlobName } = require('./check-inputs');
function digest(text) {
  let h = 14695981039346656037n;
  for (const b of Buffer.from(text, 'utf8')) h = BigInt.asUintN(64, (h ^ BigInt(b)) * 1099511628211n);
  return h.toString(16).padStart(16, '0');
}
function readReport(output, { readText, readOpen, failed }) {
  const lines = output.split(/\r?\n/).filter(l => l.startsWith('{') && l.includes('"editorVersion"'));
  if (!lines.length) return null;
  let report;
  try { report = JSON.parse(lines[lines.length - 1]); } catch (_) { throw new Error('Malformed compiler editor report'); }
  if (![1, 2].includes(report.editorVersion) || report.positionEncoding !== 'utf-32' || report.algorithm !== 'fnv1a-64-utf8' ||
      typeof report.ok !== 'boolean' || report.ok === failed || !Array.isArray(report.inputs) ||
      !Array.isArray(report.diagnostics) || !Array.isArray(report.types)) throw new Error('Unsupported or inconsistent compiler editor report');
  // Version 1 compilers still provide ordinary type hovers. Unknown resource
  // schemas are ignored without discarding valid diagnostics/types.
  // Resource version 2 adds the status `conditional` and what it assumes; an
  // extension that reads only version 1 shows no bound rather than a proved one.
  const resourcesSupported = report.editorVersion === 2 && [1, 2].includes(report.resourceVersion) && report.resourceModel === 'native-source-v1';
  if (resourcesSupported && (!Array.isArray(report.resources) || !['complete', 'budget-limited', 'not-requested', 'check-failed'].includes(report.resourceStatus)))
    throw new Error('Invalid compiler resource report');
  report.resources = resourcesSupported ? report.resources : [];
  if (report.builtins !== undefined && (!report.builtins || typeof report.builtins !== 'object' ||
      Array.isArray(report.builtins) || Object.values(report.builtins).some(t => typeof t !== 'string')))
    throw new Error('Invalid builtin signature table');
  if (report.imports !== undefined && (!Array.isArray(report.imports) || report.imports.some(e =>
    !e || typeof e.spec !== 'string' || !(e.from === '' || path.isAbsolute(e.from)) ||
    (e.file !== null && (!path.isAbsolute(e.file) || !path.isAbsolute(e.candidate) || typeof e.hash !== 'string')))))
    throw new Error('Invalid compiler import metadata');
  const texts = new Map(), dirty = new Set();
  for (const input of report.inputs) {
    if (typeof input.file !== 'string' || !path.isAbsolute(input.file) || !/^[a-f0-9]{16}$/.test(input.digest)) throw new Error('Invalid compiler source metadata');
    const text = readText(input.file), open = readOpen(input.file);
    // Native source decoding strips a UTF-8 BOM before parsing.
    if (typeof text !== 'string' || (digest(text) !== input.digest && digest(text.replace(/^\uFEFF/, '')) !== input.digest)) return { stale: true };
    if (open != null && open !== text) dirty.add(input.file);
    texts.set(input.file, text);
  }
  // A working candidate read to validate a pin is a disk dependency only.
  // A second import may actually select the same file, so selection wins.
  const selected = new Set([report.root]), unused = new Set();
  for (const edge of report.imports || []) {
    if (!edge.from) edge.from = report.root;
    edge.from = path.normalize(edge.from);
    if (!edge.file) continue;
    edge.file = path.normalize(edge.file);
    edge.candidate = path.normalize(edge.candidate);
    selected.add(edge.file);
    if (edge.spec.includes('#') && edge.file !== edge.candidate) unused.add(edge.candidate);
  }
  // Earlier compilers include both parsed copies in inputs (and sometimes
  // types). Only infer a direct pin when the exact store blob was consumed
  // and there was no import failure. Never ignore a live unpinned use.
  if (!report.imports && !report.diagnostics.some(d => d.code === 'import')) {
    const blobs = new Map();
    for (const file of texts.keys()) {
      if (path.basename(path.dirname(file)) === 'store' && path.basename(path.dirname(path.dirname(file))) === '.fpr')
        blobs.set(path.basename(file), file);
    }
    report.legacyPins = new Map();
    if (blobs.size) for (const [file, text] of texts) {
      for (const spec of imports(text).specs) {
        const [name, pin] = spec.split('#');
        const candidate = path.resolve(path.dirname(file), name.endsWith('.fpr') ? name : name + '.fpr');
        const blob = blobs.get(pinBlobName(pin));
        if (blob) {
          report.legacyPins.set(path.normalize(file) + '\0' + spec, blob);
          if (texts.has(candidate)) unused.add(candidate);
        }
        else selected.add(candidate);
      }
    }
  }
  for (const item of report.diagnostics) selected.add(item.file);
  for (const name of selected) unused.delete(name);
  report.unselected = unused;
  report.types = report.types.filter(t => !unused.has(t.file));
  if ([...dirty].some(name => !unused.has(name))) return { stale: true };
  for (const d of [...report.diagnostics, ...report.types, ...report.resources]) {
    if (typeof d.file !== 'string' || !path.isAbsolute(d.file) || !d.start || !Number.isSafeInteger(d.start.line) || d.start.line < 0 ||
        !Number.isSafeInteger(d.start.character) || d.start.character < 0) throw new Error('Invalid compiler source position');
  }
  if (report.diagnostics.some(d => typeof d.message !== 'string' || ![1, 2, 3].includes(d.severity)) ||
      // a failed check still carries the types inference produced (minus the
      // definitions a type error names), so hovers survive an error elsewhere
      report.types.some(t => typeof t.name !== 'string' || typeof t.type !== 'string' || !texts.has(t.file))) throw new Error('Invalid compiler diagnostics or types');
  if ((!report.ok || report.resourceStatus !== 'complete') && report.resources.length)
    throw new Error('Unexpected resource evidence');
  for (const r of report.resources) {
    if (!texts.has(r.file) || typeof r.name !== 'string' || typeof r.declaration !== 'string' || !validSummary(r.summary))
      throw new Error('Invalid compiler resource summary');
  }
  return { report, texts };
}
function validSummary(s) {
  const strings = xs => Array.isArray(xs) && xs.every(x => typeof x === 'string');
  const bound = (b, unit) => b && b.unit === unit && ['proved', 'conditional', 'unknown'].includes(b.status) &&
    typeof b.display === 'string' && strings(b.unknowns) && (b.assumes === undefined ? b.status !== 'conditional' : strings(b.assumes)) &&
    b.expression && typeof b.expression.op === 'string';
  const equation = e => e && bound(e.work, 'abstract-operations') && bound(e.allocation, 'requested-cell-bytes');
  return s && s.scope === 'native-source' && s.provenance === 'checked-source-cost-equations' &&
    Array.isArray(s.parameters) && s.parameters.every(x => typeof x === 'string') &&
    Array.isArray(s.domains) && s.domains.every(x => typeof x === 'string') &&
    equation(s.inferred) && equation(s.effective) && s.declared &&
    (!s.declared.work || bound(s.declared.work, 'abstract-operations')) &&
    (!s.declared.allocation || bound(s.declared.allocation, 'requested-cell-bytes'));
}
module.exports = { digest, readReport };
