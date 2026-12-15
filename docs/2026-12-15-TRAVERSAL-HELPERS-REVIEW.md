# Review of recursive traversal helpers in FP-RISC

15 December 2026 · Source review at `06676db3` · Recommendations for discussion

## Finding

Start with the repeated reverse-onto operation, the two result collectors
and the duplicate type substitution in the compiler. Each has a clear
candidate for a shared implementation. Keep explicit workers where they
express an algorithm, carry a termination proof or enable an optimization.

The standard library contains **203 distinct helper names within 35 files**
when counted as unique (file, name) pairs matching the naming convention
below. The count includes 29 in `std/list` and 15 in `std/string`. It measures
how often the convention appears. It cannot tell us how many functions are
redundant. For example, the most obvious duplication falls outside the
count entirely. **18 modules define the same one-line `rev` function.**

This review covers FP-RISC library code and the Haskell compiler. The
rewrites below are proposals. Their safety, generated code and performance
have yet to be tested.

## Where a shared implementation would help

### Reverse onto a list

The repeated definition is

```fpr
rev xs acc = case xs of Nil -> acc | x :: r -> rev r (x :: acc).
```

[`std/list`](../std/list.fpr#L88-L92) already implements this as
`revOnto`. Use `L.reverse xs` for an empty accumulator and `L.revOnto xs acc`
when the caller supplies a suffix. Reversing and then appending would
traverse the reversed list again.

Start in modules that already import `list`. Check the dependency graph
before adding imports to low-level modules. If the dependency would form
a cycle, consider a small shared primitive beneath both modules. Check
exported signatures and downstream callers before deleting a helper.

### Collect successful results until the first error

[`std/result`](../std/result.fpr#L37-L64) has two tail-recursive loops.
`collectGo` inspects each result directly. `traverseGo` first applies a
function, then performs the same inspection. The public definition could
be as small as

```fpr
collect rs = traverse (fn result -> result) rs.
```

Keep `traverse` as the primitive. Implementing it as `collect (L.map f xs)`
would evaluate the entire map in a strict language, including calls after
the first error. Test first-error selection, callback count and output order.
`oks` has a different contract because it skips failures and continues.

### Map over expression lists

[`std/clientcalc`](../std/clientcalc.fpr#L81-L127) contains two list walkers
that call an evaluator on each element. For example, the existing worker is

```fpr
intsGo env xs = case xs of Nil -> Nil | x :: r -> intGo env x :: intsGo env r.
```

The candidate replacement is

```fpr
intsGo env xs = L.map (intGo env) xs.
```

The analogous rewrite applies to `textsGo`. These are useful tests of the
termination checker because the evaluators recurse through expressions
containing lists. Check that passing an evaluator as a callback preserves
the proof of structural descent. Keep the explicit recursion if the proof
is lost. Do not add `unsafe` to make the rewrite pass.

### Share word and line scanning

[`std/string`](../std/string.fpr#L72-L130) implements both list-producing
and folding versions of word and line scans. Let the folds own boundary
detection and keep list construction in the wrappers. For example,

```fpr
words s = rev (foldWords (fn acc word -> word :: acc) Nil s) Nil.
lines s = rev (foldLines (fn acc line -> line :: acc) Nil s) Nil.
```

Compare empty input, repeated whitespace, blank lines, CRLF, final newlines
and multibyte text. Preserve the existing string scanning primitives and
measure whether the compiler eliminates the callback in the hot loop.

### Share type and row substitution in the compiler

[`freshenScheme` and `skolemize`](../compiler/Infer/Unify.hs#L165-L230)
contain identical mutually recursive `goT` and `goR` walks. Both substitute
type and row variables through applications, functions, records, tuples
and layouts. Extract a pure helper with an interface such as

```haskell
substituteTypeVars :: IntMap Type -> IntMap Row -> Type -> Type
```

Keep variable creation in the callers. Freshening creates unification
variables. Skolemization creates rigid type constants to check declared
signatures. Both currently use fresh row variables. Preserve fresh-ID order,
quantifier lists and the behavior of variables absent from the maps.
Test polymorphic signatures, nested records and rejected over-general
signatures before extending this approach to other compiler passes.

## Which abstractions are worth adding?

Prefer existing `map`, `indexedMap`, `filterMap`, `fold`, `find`, `any`
and `Result.traverse`. For instance, finding the first negative number
already fits `L.find (fn x -> x < 0) xs`. Add a new operation when several
callers share a contract that the existing library cannot express cleanly.

| Candidate | Contract to establish |
|---|---|
| `List.mapAccum` | Thread state left to right while producing one result per input |
| `List.foldWhile` | Continue with a new accumulator or stop immediately with a result |
| `List.foldResult` | Return the first error without visiting the remaining elements |
| `List.indexedFold` | Expose a zero-based index without constructing indexed pairs |
| `List.scan` | Produce successive accumulators and specify whether the seed is included |
| `List.unfold` | Generate elements from state with an explicit bound or decreasing measure |
| `String.foldBytes` | Visit bytes in order without allocating an intermediate list |
| `String.scanWhile` | Return a stopping byte offset with explicit bounds and progress rules |

For a first pilot, try `mapAccum` and `foldWhile`. Verify callback order,
early exit, size contracts and linear ownership. An arbitrary unfold has
no structural input to consume, so it needs a separate termination argument.

Other candidates need a closer comparison. [JSON](../std/json.fpr) and
[JSON documents](../std/jsondoc.fpr) share scanning tasks but report some
errors differently. Compare digit and escape handling before sharing a
scanner. Preserve the different ordering rules of [maps](../std/map.fpr)
and [sorted maps](../std/sortedmap.fpr), and the sequencing guarantees of
[effectful traversals](../std/effect.fpr).

## Compiler constraints and acceptance criteria

[`ListFusion.hs`](../compiler/Core/Typed/ListFusion.hs#L805-L809) checks
worker names and shapes for `foldGo`, `mapGo` and `filterGo`. Replacing
these workers can silently disable fusion even when output is identical.
Keep them stable until the compiler can recognize equivalent checked
traversals and reject lookalikes with different behavior. This connects
to the [shared optimization analysis proposal](2026-12-15-SHARED-OPTIMIZATION-INTENT.md).

| Stage | Work | Evidence required |
|---|---|---|
| 1 | Reuse reverse-onto and result traversal | Matching results and errors, no import cycles or unintended API changes |
| 2 | Pilot missing combinators on real callers | Checked termination, size and ownership contracts, no new unsafe exemptions |
| 3 | Consolidate string scans and selected parser helpers | Boundary tests, matching diagnostics and equivalent byte offsets |
| 4 | Extract compiler type substitution | Matching inference results, fresh IDs and signature refusals |
| 5 | Generalize fusion recognition where needed | Positive and negative fusion tests, generated code inspection |
| 6 | Compare the abstractions with hand-written loops | Matched native and Sol runs reporting time, allocation and stack use |

Benchmark each change against its original worker as it lands. Include
empty, small and large inputs, early and late failures, and captured
callbacks. For hot loops, inspect intermediate lists, closure allocations,
indirect calls and stack growth. Record compiler revision and target.

The suggested 40–60% reduction in boilerplate is an exploratory estimate.
First classify the genuinely repetitive workers and count their lines.
Use that subset as the baseline. Renaming a worker has no value by itself.

## Reproducing the inventory

Run from the repository root with ripgrep built with PCRE2. The first
command counts each file and matching top-level name once across clauses.
The second finds exact copies of the reverse worker, including its spacing.

```sh
rg --no-heading -o --replace '$1' -P -g '*.fpr' \
  '^((?:go(?:[A-Z0-9]\w*)?|[a-z]\w*Go(?:[A-Z0-9]\w*)?))[ \t]+(?!:)[^\n=]*?=(?![=>])' std |
  sort -u | cut -d: -f1 | sort | uniq -c | awk '{s+=$1} END {print s,NR}'

rg -lFx -g '*.fpr' \
  'rev xs acc = case xs of Nil -> acc | x :: r -> rev r (x :: acc).' std | wc -l
```
