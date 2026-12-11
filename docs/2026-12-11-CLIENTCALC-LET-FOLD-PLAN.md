# std/clientcalc: let and fold (plan for 0.23)

Status: plan, not started. The other 0.23 item is passkeys:
[2026-12-11-PASSKEYS-PLAN.md](2026-12-11-PASSKEYS-PLAN.md). Written 2026-12-11 against `std/clientcalc.fpr`
(204 lines) on the `media-captions` branch.

## Why

clientcalc expressions are trees with no sharing and no iteration. Callers
work around both in FP-RISC at build time, and the result is large and fixed:

- **No sharing.** The video platform's ABR rule (`src/abr.fpr`) uses
  `estimate` (a harmonic mean of the last five throughput samples) inside
  `covers`. `estimate` contains `inverse` twice. `covers` contains `estimate`
  twice and runs once per rung and once more for the step up. Each copy is
  pasted in full. Measured: `C.jsInt (Abr.rule 4)` is **46,669 bytes** of
  JavaScript, `rule 8` is **91,989**, and `estimate` alone is 2,640. The
  browser also recomputes the mean at every use, at each segment boundary.
- **No iteration.** Loops over rungs and samples are unrolled with `L.fold`
  over `L.range 0 (most - 1)` when the expression is built. So the rule is
  built for a maximum ladder size `most`. `vp serve` picks it from the
  largest ladder on disk at startup. A later upload with more rungs plays
  without adaptation until the server restarts, and the page says so. The
  sample window (5) is fixed the same way.

## What the code constrains

1. **Termination is proved by structure.** `intGo`, `boolGo`, `textGo`,
   `listGo` and `astInt` and the rest are declared with
   `(e : IntExpr | measure e)`. A higher-order `Let e (fn x -> body)` produces
   its body by calling a function, so the body is not a subterm, and the
   measure no longer proves termination. **So the stored form must be first
   order, with named variables.** An HOAS-style helper can sit on top of it
   (see "Names" below).
2. **There are four separate expression types** (Int, Bool, Text, IntList,
   plus TextList), and `Env` is public. `std/media` builds
   `C.Env number text sequence` directly. Local bindings therefore go in a
   separate scope argument that the evaluators thread through internally.
   `Env` and the `evalInt`/`integer`/... signatures stay the same.
3. **Lowering produces a `JS.Expr`, not statements.** That is already handled
   for `Mod` and `Maximum` with an immediately called `JS.Function`. Let can
   be lowered the same way, so `astInt` stays an expression lowering.
4. **Every operation is checked arithmetic on BigInt** (`_int`). A fold body
   lowered through `astInt` keeps that check on every step, so overflow
   behaves the same natively and in the page.

## Design

### New constructors (first scope: what ABR needs)

```
IntExpr     += Var String
             | LetInt String IntExpr IntExpr          # let k = e in body
             | LetList String IntListExpr IntExpr     # let k = list in body
             | FoldInt String String IntListExpr IntExpr IntExpr
                 # FoldInt acc x list init body: left fold, body sees acc and x
IntListExpr += ListVar String
             | Range IntExpr IntExpr                  # a..b inclusive, empty when a > b
             | MapInt String IntListExpr IntExpr      # optional, see below
```

- Kinds are kept apart, like the rest of the module. An unbound `Var` or
  `ListVar`, or a variable of the wrong kind, is a generation-time error (see
  Scope check).
- `LetList` is the important one: `recent`, the sorted samples, and similar
  values get bound once and read by index.
- `MapInt` is optional. It covers "per-rung value, then Maximum"
  without needing a tuple accumulator. Leave it out unless ABR needs it.
- Text and TextList get let/var forms in a second step, only if `clock` or
  the POS code ask for them. Nothing needs them today.

### Native evaluation

- Add an internal `Scope` (two association lists: Int and List Int). Pass it
  as `intGo scope env e`, and so on.
- `Var k` looks in the scope first. There is no fallback to `env`, so
  `Number "k"` and `Var "k"` stay distinct.
- `LetInt k e b` → `intGo (bindInt k (intGo scope env e) scope) env b`. The
  binding is strict, which matches JavaScript.
- `FoldInt a x xs i b` → fold over `listGo scope env xs`, evaluating `b` with
  `a` and `x` bound.
- **Risk:** the measure checker may not accept `intGo` called on the
  subterm `b` from inside the lambda passed to `L.fold`. If it doesn't, write
  a helper `foldGo` measured on the list and mutually recursive with `intGo`
  on `b`, the same way `intGo` and `listGo` already call each other through
  `Length`. Check this first; it decides how the evaluator is written.

### Lowering

- `Var k` → `JS.Name (mangle k)`. `mangle k = "v_" ++ k`, after checking that
  `k` matches `[a-z][A-Za-z0-9]*`. The prefix keeps local names away from the
  runtime helpers (`_int`, `_number`, `_at`) and the calculation's own `env`
  and `ms` parameters.
- `LetInt k e b` → `((v_k) => b)(e)`, built as
  `JS.Call (JS.Function [mangle k] [JS.Return b']) [e']`. Shadowing then
  works the way JavaScript scoping does, and the native scope list does the
  same.
- `FoldInt a x xs i b` →
  `xs'.reduce((v_a, v_x) => b', i')`. The second argument to `reduce` is
  always given, so an empty list returns `init`, as `L.fold` does.
- `Range a b` → a call to a new runtime helper `_range(a, b)`, added next to
  `_at` in the browser helpers (`BC.accessorNodes`). It returns
  `[a, a+1n, …, b]` as BigInt values and `[]` when `a > b`.

### Scope check

`scopeProblems : IntExpr -> List String` walks the tree with the names in
scope and lists unbound and wrong-kind variables. `astInt` runs it at the top
and calls `error` with the list. A bad expression then fails on the server
when the page is generated, not with a `ReferenceError` in a viewer's
browser. The native evaluator gives the same message for the same mistake.

### Names: an optional HOAS helper

Explicit names are the base. A thin helper for authors:

```
letInt  : String -> IntExpr -> (IntExpr -> IntExpr) -> IntExpr .
letInt k e f = LetInt k e (f (Var k)).
foldInt : String -> IntListExpr -> IntExpr -> (IntExpr -> IntExpr -> IntExpr) -> IntExpr .
```

The author picks the name, the scope check catches mistakes, and the body
never spells `Var` by hand. Automatic fresh names (the "apply the body to a
probe to find the next free index" trick) cost one extra evaluation of the
body per nesting level in a strict language. That is exponential in depth,
so it's left out.

### Cost and bounds

A fold costs one step per list element. `Range a b` allocates `b - a + 1`
elements. Following docs/BOUNDS.md, there is **no silent cap**. The
expression author is the one who chooses what to range over, and in ABR
that's the rendition count from the video's own metadata. The cost model goes
in the module header: "a fold's cost is its list's length; Range builds its
whole list." **Decided (owner, 2026-12-11):** `Range` stays unlimited; no
`RangeAtMost`.

## Using it in the video platform (after the std change ships)

- `inverse` becomes `FoldInt "acc" "s" recent (Literal 0) (…Quot scale (atLeast1 (Var "s"))…)`.
- The rule is wrapped in `LetList "recent" (TakeLast 5 throughputs)`,
  `LetInt "inverse" …`, `LetInt "estimate" …`, so each value is computed once.
- `fits` and `viewportCap` become folds over `Range (Literal 0) top`, and
  `rule` loses its `most` argument.
- `vp serve` stops computing the largest ladder, and the watch page loses the
  "restart vp serve" notice.
- The 2018-case differential test (`tests/abr.fpr` against
  `tests/lib/abr-native.fpr`) stays as it is and must still pass. Add cases
  with ladders of 6 and 10 rungs, which the fixed rule couldn't represent.
- Expected size: a few KB, and the same for any ladder. Measure it with the
  same `strlen (C.jsInt …)` probe and record it.

## Steps

1. **Evaluator spike** (½ day). `Var`/`LetInt`/`FoldInt` in `intGo` only,
   to settle the measure question in "Native evaluation". Everything else
   depends on it.
2. **Full native side** (½ day). `LetList`, `ListVar`, `Range`, the scope
   check, and the `letInt`/`foldInt` helpers.
3. **Lowering + `_range`** (½ day). Name mangling and `reduce`.
4. **Tests** (1 day).
   - `tests/std/clientcalc.fpr` and `.expected`: shadowing, nested
     let-in-fold and fold-in-let, an empty fold, `Range` with `a > b`,
     overflow inside a fold body, and an unbound or wrong-kind variable
     refused.
   - `tests/check_client_calculations.cjs`: the same cases evaluated
     natively and in the browser, with results compared.
   - `tests/check_live_media.cjs`: an ABR rule with a ladder larger than any
     startup value.
   - Run std-golden, stdcheck, and `--only` the clientcalc and media Sol
     checks.
5. **Docs** (¼ day). The module header's cost model, an entry for this
   change in docs/README.md, and an updated docs/2026-12-10-STD-MEDIA.md
   (`Media.highest` gains a fold form; the old one is kept).
6. **App migration** (½ day, after 0.23.0 ships). Covered in "Using it in the
   video platform".

About 3 to 3½ days in all, most of it tests. The release itself follows the
usual recipe.

## Not in scope

- General recursion or user-defined functions in clientcalc. A fold over an
  existing list is enough, and it keeps "every expression terminates" true.
- Floats. ABR stays in integers.
- Text/TextList let forms, until something needs them.
