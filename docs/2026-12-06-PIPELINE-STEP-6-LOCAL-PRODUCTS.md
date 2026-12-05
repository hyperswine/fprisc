# Pipeline consolidation, Step 6, slice 6a: loop twins and local products on typed Core

6 December 2026. Branch `pipeline-consolidation`. First slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [Step 5 slice 3.3a](2026-12-06-PIPELINE-STEP-5-CONSUMING-WORKERS.md).
Step 6 deletes the erased optimizer from the native path. This slice
removes the two erased passes that ran before its normalization.

## Result

- The erased optimizer (`Core.Opt.Pipeline`) loses `MakeWorkers` and
  `LocalProducts`. It now runs `NormalizeForReuse`, `ReuseConstructors`,
  `BuildStrings`, `PairReturns` and `LocalPacks`.
- `FPR_SCALAR_WORKERS` is removed. It was opt-in (since `1695e4de`) and only
  reached the erased worker pass.
- Typed product returns (`Core.Typed.ProductReturns`) now give loops their
  register twins too, except a loop the region plan gives a loop region.
- A new link stage, "checked local products" (`Core.Typed.LocalProducts`),
  takes apart, on checked code, the tuples, records and constructors that
  are built only to be taken apart. It runs before TRMC.
  `FPR_NO_LOCAL_PRODUCTS=1` turns it off.
- Both corpora compile with 0 failures. Both are smaller and allocate in
  fewer places than before the slice: posix 90,328 -> 90,103 allocation
  sites, QOS 173,806 -> 173,776.
- `measure` in `scene2d.fpr` is no longer kept on the erased lowering for
  reuse (QOS 14 programs -> 0). `adapt` in the shell's input adapter now is
  (7 programs), with the same allocation count as before (see "What is
  left").
- Benchmarks: times, peak memory and output unchanged.
- Compile cost: +0.16% and +0.13% allocation over the slice's base.

## Loop twins

Slice 2 of Step 5 left loops to the erased `PairReturns`: a loop that
returns a product kept its erased twin. `admitted` now admits a loop as well,
unless the loop or a member of its cycle has a planned loop region (the
plan's `planMembers`). That loop keeps its cell protocol, and the erased
pass still serves it. A self-recursive twin calls itself, so `LowerTyped`
makes its self tail call the loop (`TBr`), and the twin is the loop.

The planned set reaches the stage from emission (`Emit.loopMembers`)
through `Link.linkImage` (`productReturnsLinked`).

## Local products

The erased `LocalProducts` worked on erased Core after normalization, where
every call was already a let-bound variable and a constructor a `CMk`. The
typed stage does the same on checked code, before TRMC, and the result is
verified again (`rewriteClosed`).

```
zipV xs ys = case (xs, ys) of (x :: xr, y :: yr) -> ... | _ -> Nil
sized a (nw, nh) = ...;  measure ... = ...; sized a (iw + 2 * p, ih + 2 * p)
inner = if isRow a then (mw + gaps, mh) else (mw, mh + gaps); (iw, ih) = inner
sPut ss (Sess i u c n) = Sess i u c n :: sDel ss i
```

**Rewrite 1, at every width.** A local, or a case scrutinee, whose value is a
tuple, record or constructor written in place, and that is read only by
field, by a pattern that takes it apart, or as a scrutinee whose patterns
take it apart, gets a local per field. The fields are evaluated where the
product was, in field order. A case over it matches the fields. Details:

- **Several scrutinees.** The inliner binds each argument (`Let p arg`)
  and keeps the clauses as a match over all parameters. A tuple read at one
  place of such a match is taken apart at that place (`expanded`). This is
  how `sized`'s pair goes.
- **Aliases.** Closing binds a case's scrutinee to a local of its own
  (`Let t (Var s)`). A local bound to the product's local is the same
  product (`aliases`), and its let goes.
- **Entry ticks.** An inlined constructor function's value is
  `Sequence EntryTick product`. The tick still runs first, in front of the
  field locals (`ticked`).
- **Constructors.** A constructor of a linear type is left alone.
  A constructor whose fields have no declared types gives each pattern of
  it type variables of its own. Its fields are matched directly only where
  the pattern types equal the field types (`agrees`). Otherwise the
  verifier refuses the match.

**Rewrite 2, at the widths `copied` admits.** A local whose value is a tree
of tests ending in one tuple or record shape on every path gets one copy of
the tree per field. The tree is `Core.Typed.Reuse.cheapTree`: cheap, pure,
at most 64 nodes, now also over `MatchTail` (an `if` on a call becomes one).
The lets and entry ticks in front of the first test run once, outside the
copies (`prefix`, `branching`). A first test whose condition is not a
variable gets it bound to a local there (`headTest`). Where private
products exist (posix, pairs on), trees of two to eight fields are left to
the erased `LocalPacks`, which answers them through one join. On QOS every
width is copied.

## What differs

Against the slice's base (`89778a83`), same corpus lists:

| | posix (151) | QOS (161) |
|---|---|---|
| compile failures | 0 | 0 |
| allocation sites (`fpr_alloc` calls) | 90,328 -> 90,103 | 173,806 -> 173,776 |
| emitted assembly bytes | 17,589,346 -> 17,581,257 | 23,327,691 -> 23,327,129 |
| programs with fewer / more sites | 11 / 6 | 20 / 1 |
| assembly byte for byte the same | 124 | 139 |
| functions kept on the erased lowering for reuse | 0 -> 0 | 14 (`measure`) -> 7 (`adapt`) |

Without the typed stage (the erased passes removed, nothing in their place),
QOS had 174,016 allocation sites: `zipV` in the prelude and `measure` and
`body` in `scene2d.fpr` each built one or two cells more. With it, `body` is
back where it was and `measure` builds one cell fewer than before (`inner`
is taken apart too).

Where a program has more sites:

- `tests/std/game.fpr` (+3): the loop twins of `play` and `drainJobs`,
  which return products from a loop the region plan does not cover.
- `run` of the shared test runner (+1 in `semver_toml`, `parse`,
  `geom_color`): a one-field product.
- `main` of `tests/std/ui.fpr` (+1, a record built once) and the field
  worker of `runCase` in `examples/wasm/wasmtest.fpr` (+1): from removing
  the erased pre-passes, the same with the typed stage off.
- `withCart` and the field worker of `note` in QOS `tests/pos.fpr` (+1
  each): `Sess` declares its fields without types, so the inlined
  `sPut ss (Sess i u cart n)` builds a `Sess` whose patterns' types differ
  from its fields' (the constructor rule above).

## Measured

- Benchmarks: the 17 executables of the usual table (apps, clbg, sha,
  strbuild, helpers), built by the base and by this compiler with separate
  caches, best of 7. Ratios 0.86-1.005. The three under 0.86-0.92 run in 5
  ms, where start-up dominates. Output and peak memory are the same for
  every one. Of the 34 benchmark executables built, 28 are byte for byte
  the same. The other six are five of the clbg programs (all in the timed
  table) and `vecread`. `tests/bench/workers.fpr` needs its harness's C
  helpers and fails to link with `fpr build` on both compilers.
- Compile cost, bytes allocated (`+RTS -s`, fresh units), base -> this ->
  this with the stage off: `examples/logbook.fpr` 53,767,776,328 ->
  53,851,663,064 (+0.16%) -> 53,719,593,760, `examples/pos1.fpr`
  73,133,400,384 -> 73,226,647,608 (+0.13%) -> 73,067,133,640. Wall time
  29.6-29.9 s and 40.9-41.0 s. The stage costs about 0.25%. Removing the
  erased passes gave back about 0.1%.

## The gate

The stand-in for QOS `check-all`, from QOS `0121251` with this tree as
`FPRISC_ROOT`:

- `fpr sol tools/sweep.sol`: Sol build, package and run smoke passed.
- `fpr sol tools/native-fixtures.sol plic blockrange`: 2 passed.
- `fpr sol tools/native-image-check.sol rv64`: 3 passed.
- All 161 programs of the QOS corpus compile for `qa64` (0 failures).

## Verification

- `make unit-tests`: 57 suites pass. New: `TypedLocalProducts` checks:
  - a local only taken apart;
  - a local used whole, which keeps its product;
  - a case over a tuple written in place;
  - a tuple read as one of several scrutinees (the inliner's form);
  - a tree after a call, copied per field with the call made once, and
    not copied at a width left to the erased packs;
  - a constructor matched through an alias.

  `TypedProductReturns` checks that a loop without a planned region is
  admitted and that its twin calls itself. `CorePipeline` and
  `OptRegression` follow the erased pass list. `CompilerOptions` covers
  `FPR_NO_LOCAL_PRODUCTS`.
- Sol checks (`tests/run.sol --jobs 5`): 50 run, 0 unexpected outcomes.

## What is left

- **`adapt`** is kept on the erased lowering because the erased reuse pass
  finds a cell there that typed reuse does not, since the erased pre-passes
  no longer reshape it first. Its allocation count is unchanged. This has
  to close before the erased lowering can go.
- **Constructors with untyped fields** (`withCart`): taking them apart
  needs the pattern's type variables replaced by the field types over the
  body.
- **Erased passes still on the native path:** `PairReturns` (variant returns
  and loops with regions), `LocalPacks` (joins at widths 2-8 where pairs are
  on), and the reuse pass's list-spine, element and owned-map workers
  (`Reuse.ListSpine`). Then ARC in `LowerTyped`, and the rest of Step 6.
