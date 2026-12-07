# Pipeline consolidation, Step 6, slice 6f: local packs on typed Core

6 December 2026. Branch `pipeline-consolidation`. Sixth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6e](2026-12-06-PIPELINE-STEP-6-JOIN-TWINS.md).

## Result

- Local packs are now made on typed Core by
  `Core.Typed.LocalProducts.localPacksClosed`, the last link stage
  ("checked local packs"). A local qualifies when its value is a cheap tree
  of tests that ends in one tuple or record of two to eight fields, or in
  an update of a record planned over one layout. The local must be read
  only by field, or not at all (a value only evaluated). The tree stays
  where it is, marked with a new typed node, `LocalPack`. Erasure and the
  typed plan write each product in the tree as `$product.packN` of its
  fields. The shared lowering answers those in registers, and the branches
  meet in one join.
- The erased `LocalPacks` pass, which made these after erasure, is deleted
  (`Core.Opt.Pipeline.localProductsWith`). Before deleting it, the posix
  corpus was built with the pass on and with it switched off: all 151
  programs were byte-identical, so the typed stage left it nothing to do.
  QOS never ran it. A function with a pack is now lowered from typed Core.
- posix, against 6e at the same codegenRev (280):
  - functions lowered from erased Core: 299 -> 265. Kept for a `$worker.`
    call: 165 -> 144; kept for a late erased pass (`optimized`): 29 -> 16;
  - 0 failures; 140 of 151 programs byte-identical; allocation sites
    90,502 -> 90,479; emitted assembly 17,631,257 -> 17,629,274 lines;
  - allocations made at run time went down in six of the seven changed
    tests measured, and stayed the same in the seventh (see "What
    differs").
- QOS, against 6e at the same codegenRev: 0 failures; 160 of 161 programs
  byte-identical; allocation sites 173,765 -> 173,764 (`lStep` in
  `programs/system.fpr`); emitted assembly 23,327,397 -> 23,327,366 lines.
  The same functions are kept on erased Core: 15 untyped, 9 that call a
  worker. QOS makes no packs. The one change comes from the copies, which
  now also take a tree after a pattern binding (see "The stage").
- The pool-reset analysis that guards erased reuse now knows that a pack is
  not a call (`Reuse.Analysis.poolResetters`). Without that, a function
  with a pack, and every function that calls it, counted as one that may
  reset the pool, and `tests/bench/apps/sim` lost all its list-spine
  workers (see "A pack is not a call"). Neither corpus changed with the
  fix.
- Benchmarks: every program has 6e's peak memory and output. Only
  `apps/sim` and `clbg/spectralnorm` have code that differs from 6e; the
  rest differ only in the revision stamp. Both run within noise of 6e (see
  "What differs").

## The stage

`Core.Typed.LocalProducts` already had two rewrites:

- a product written in place and only taken apart gets a local per field,
  at every width;
- a cheap tree of tests ending in one product gets a copy of the tree per
  field, only at the widths that are not packed.

Slice 6f adds a third rewrite as the last link stage, after variant
returns. The erased pass also ran last, because every twin is made by then.

```
next = if charAt s i == 10 then (l + 1, 1) else (l, c + 1);
case next of (l2, c2) -> lineCol s (i + 1) at l2 c2
```

- The value must be a tree of lets, `if`s and one-scrutinee `case`s. It
  must end in one tuple or record shape of two to eight fields on every
  path that does not fail. The test is `Core.Typed.Reuse.cheapBranches`,
  the copies' test without their 64-node bound, since nothing is copied.
- The local must be read only by field, and at least one field must be
  read. A read by field is a record field, a pattern or `case` that takes
  it apart, or an update that keeps some field (`readOnly`, as for the
  copies).
- The lets, pattern bindings and entry ticks in front of the first test
  move out, in front of the binding; they run once either way. The rest of
  the tree is wrapped in `LocalPack`.
- `Core.Typed.Verify` accepts `LocalPack` only as the value of a let or a
  pattern binding, or as the first part of a sequence. It checks that
  every product in it has two to eight fields, that an update in it is
  planned over one layout, and that no `case` in it would get a join from
  erasure.
- `Core.Typed.Erase` and the typed plan (`Codegen.LowerTyped.planExpr`)
  write each product of the tree as `$product.packN` of its fields, the
  form the erased pass made. `Codegen.Lower` already lowered a let of such a
  tree as one join with a parameter per field, and a field read of the
  local as that parameter.
- The stage runs only where packs were admitted before, at `typedReuse`'s
  widths: 64-bit hosted Base with pair returns, not ARC. QOS and RV32 never
  see a `LocalPack`.

The copies also gain pattern bindings in front. Both rewrites used to
refuse a tree after `let (i, m1) = mutmapSlot m k`, because only lets and
entry ticks counted as its front. std/mutmap's `member` is inlined in this
form.

The loop helpers (`$loop.in.*`) are built at emission from typed
functions. The erased pass never saw them; they now inherit the typed
packs. Most of the allocation sites the corpus lost are in such helpers
(see "What differs").

## What the erased pass still found

Each corpus run below was compared with a build that has the erased pass
switched off. Two runs found something the typed stage missed.

### Updates of a record of one layout

The first run left three programs that the erased pass still changed:
`printer-host`, `printer-telemetry` and `mqttpump`. All three import
std/mqtt, and every miss was in its `next`:

```
| (Ok step, conn) ->
    current = {fresh | connection = conn};
    case step of
      T.End -> lost T.EndOfStream current
    | ...
```

`current` is read only by field, in each arm of `case step of`. Closure
conversion makes those arms join points (`$typed_join_2` to
`$typed_join_4`), and 6e gave the join points return twins. Each program
has the three join points and their three twins, all kept on erased Core
until this slice.

The record's type is open in its row, but the program has one layout with
those fields. So the update's plan has one branch, and erasure writes it
as one product of every field of that layout
(`Core.Typed.Erase.plannedUpdate`): a let of the record, a test of its
layout, the product, and a failure. A pack can end in that, so the stage
now takes such an update as a leaf (`packLeaf`). A field read of the local
can only find that layout, so the pack answers every read. Two rules keep
this safe:

- An update planned over two layouts is not packed: a field's place
  differs between them. The verifier refuses one.
- The copies do not take updates. They would read the record once per
  copy.

### Values only evaluated

The second run left one function, `main` in `tests/std/mqttpump`, where a
pattern binding leaves out a field:

```
(again, _) = Q.takeNotices drained;
```

`takeNotices` answers `(client.undelivered, {client | undelivered = Nil})`.
Rewrite 1 takes that tuple apart and still evaluates the left-out field, for
its traps, as the first part of a sequence. The erased pass made that
discarded record a pack, so no cell was built for it. The stage now packs
a value that is only evaluated in the same way. Erasure gives a sequence a
let of an unused local, so no tag test can reach the pack.

## Two things a pack must not hold

Reading the code before the first build turned up two shapes that erasure
or the let normalization would turn into something a pack cannot be:

- A `case` arm that needs more than one test, and is not the last, gets a
  join from erasure: the arms after it become a lambda called at each
  failing test (`Core.Typed.Erase.caseArmsWith`, `$case_fb`). A lambda is
  not a product. Such a tree is not packed (`joinFree`), and the verifier
  refuses one.
- After the link stages, the erased Core of a function goes through
  `Core.Opt.Normalize.normIn`, and the typed plan applies the same rules.
  One rule moves the value of a let into a tag test when the let's body is
  only that test: `let x = v in if x is (,) then a else b`, with `x` unused
  in `a` and `b`. `Codegen.Lower` lowers a tag test of a product only on a
  variable, so a pack moved there could not be lowered. A local none of
  whose fields is read (`let (_, _) = ...`) is therefore not packed
  (`readsField`).

The erased reuse pass cannot take a pack for a dead cell. It starts only
from a let whose value ends in constructors (`Reuse.Analysis.resultShape`),
and a pack ends in calls of `$product.packN`.

## A pack is not a call

The first benchmark run had one regression, `tests/bench/apps/sim`: 1.66
times 6e's run time, and a peak of 129 MiB where 6e used 5 MiB. Its
list-spine workers were all gone. 6e made nine (`$worker.spine.*` and
`$worker.spineE.*`, for `run`'s map, its TRMC cursor and the loop), and 6f
made none.

```
move p =
  ...
  (x, vx) = bounce (p.px + p.vx) p.vx;
  (y, vy) = bounce (p.py + vy0) vy0;
  ...
run n ps = if n <= 0 then ps else run (n - 1) (List.map move ps).
```

The cause was the pool-reset analysis (`Reuse.Analysis.poolResetters`). No
reuse may span a call that can reset the pool, and the analysis counts as
such a call every name that is not a function of the program, a primitive,
or a marker it knows. It did not know `$product.packN`. Before this slice
packs were made by the last erased pass, after the reuse passes, so no
reuse pass saw one. Now they are made before erasure. `move` takes apart
two inlined `bounce` trees, both packs. So `move` counted as a function
that may reset the pool, and so did every function that calls it, up to
the loop. The list-spine rewrite (`Reuse.ListSpine`) refuses a step whose
work may reset the pool. It made no worker, and every step built a fresh
list again.

A pack is a product's fields in registers, not a call. The analysis now
lists the pack markers among the names that are not calls, beside
`$reuse.fresh`, which `Core.Typed.Reuse` writes before it runs. sim then
has 6e's nine workers again, and 6e's run time and peak (see "What
differs").

The corpora did not show this: sim is not in either. The benchmarks
include `tests/bench/apps`, and only they did.

## What differs

| functions lowered from erased Core, posix | 6e | 6f |
|---|---|---|
| all | 299 | 265 |
| kept for a `$worker.` call | 165 | 144 |
| kept for a late erased pass (`optimized`) | 29 | 16 |
| the rest (twins and walkers made by erased passes) | 105 | 105 |

The 34 functions that moved to the typed lowering are the ones whose
erased Core the erased packs changed. A function whose erased Core calls a
`$worker.` function is filed under that reason first (`Codegen.hs`,
`decide`), so 21 of them were filed there:

- std/mqtt's `next` join points and their twins, in `printer-host`,
  `printer-telemetry` and `mqttpump` (18);
- `$worker.fields.stepS` in `fixedmap`; `main` in `geom_color` and in
  `mutmap`.

The other 13 are std/store's `put`, `remove` and `wrote` in `logbook`,
`store`, `storeconc` and `storewire`, and `$worker.fields.stepS` in
`mutmap`. Their code is the same but for one empty label each.

The 16 functions still kept for a late erased pass are in
`examples/ideal/buffer` (3), `examples/swarm` (7), `tests/base/intovf` (1),
`tests/base/vecshape` (3) and `tests/pipeline/vec_callback_kinds` (2).
None of them changed with the erased packs switched off. The checking mode
names their first difference from the plan: a let sunk or used three times
in a different place, or, in `intovf` and `vecshape`'s loops, an
application.

11 programs differ from 6e. Allocation sites:

| program | 6e | 6f | where |
|---|---|---|---|
| `examples/mconf` | 644 | 641 | `$loop.in.lineCol` 6 -> 3 (the example above) |
| `tests/std/store` | 968 | 963 | `$loop.in.fill` 21 -> 16 |
| `tests/std/storeconc` | 944 | 939 | `$loop.in.writer` 21 -> 16 |
| `tests/std/storewire` | 971 | 969 | `$loop.in.fill` 13 -> 11 |
| `examples/printer-host` | 8,580 | 8,578 | std/mqtt's `flush` and its twin |
| `examples/printer-telemetry` | 1,532 | 1,530 | the same |
| `tests/std/mqttpump` | 835 | 833 | the same |
| `tests/std/fixedmap` | 422 | 421 | `main` |
| `tests/bench/clbg/spectralnorm` | 167 | 166 | `$loop.in.iterate` 3 -> 2 |

`flush` loses the cell of a record update planned over one layout. In
`spectralnorm`, `$loop.in.iterate` no longer builds `atav`'s tuple, which
comes after two pattern bindings. `logbook` and `mutmap` changed code but
not their counts.

Allocations made at run time, from cost-probe builds (`FPR_COST_PROBE=1`
at build time, `FPR_COST_REPORT=1` at run time):

| test | 6e | 6f |
|---|---|---|
| `tests/std/mqttpump` | 183 | 182 |
| `tests/std/fixedmap` | 2,154,758 | 2,154,757 |
| `tests/std/mutmap` | 4,259,439 | 4,259,439 |
| `tests/bench/clbg/spectralnorm 300` | 102 | 82 |
| `tests/std/store` | 666,469 | 666,399 |
| `tests/std/storewire` | 28,227 | 28,013 |
| `tests/std/storeconc` | 3,176,149 to 3,178,540 | 3,155,029 to 3,156,617 |

The store tests take a directory as their argument. Without one they share
a fixed directory under `/tmp`, and what an earlier run left there changes
their output and counts. These runs gave each a fresh directory: `store`
and `storewire` then give the same output and counts on every run, and
`storeconc`, which runs actors, varies by a few thousand.

Benchmarks (`tests/bench`, 35 programs built, 19 timed). The binaries of
33 of them differ from 6e's only in the revision stamp, its immediate in
one instruction, the Mach-O UUID and two page hashes of the code
signature. Two have new code:

- `apps/sim`: its loop workers (`$worker.spine.loop.$loop.in.run` and the
  `spineE` one) have the same instructions, with the moves into a join in
  another order: `$loop.in.run` is built at emission from the typed
  function, so it now has `move`'s typed packs. The other functions differ
  only in empty labels. Fifteen alternating runs, best of each:

  | | 6e | 6f before the fix | 6f |
  |---|---|---|---|
  | run time | 0.225 s | 1.96 times | 1.05 times |
  | peak | 5 MiB | 129 MiB | 5 MiB |

- `clbg/spectralnorm`: `$loop.in.iterate` builds one tuple fewer (above);
  0.99 to 1.03 times 6e.

The machine was loaded during these runs. Programs whose code is the same
as 6e's measured between 0.85 and 1.18 times 6e in the same runs, so both
results are within noise. Peak memory is 6e's on every program.

## Verification

- `make unit-tests`: all 58 suites pass.
  - `TypedLocalProducts` adds checks:
    - an update planned over one layout, read only by field, is packed;
      no update is copied per field; one planned over two layouts keeps
      its cells;
    - a tree only evaluated is packed, and not at a width that is not
      admitted;
    - a pattern binding in front of a pack is made once, outside, and a
      tree after one is copied per field;
    - the verifier accepts a pack a let binds, and refuses a pack outside
      a binding, a pack of a call, a pack of an update over two layouts,
      and a pack with an arm erasure joins (each of those functions
      verifies without its pack).
  - `CorePipeline`: the erased pass list is now `NormalizeForReuse`,
    `ReuseConstructors`, `BuildStrings`, `PairReturns`.
  - `ReuseCheck`: a pack is no barrier to a reuse, and a function with a
    pack does not reset the pool.
- Sol checks: 50 run, 0 unexpected outcomes (std golden 64 cases,
  conformance 29 cases; `compile-budget` passes).
- posix corpus: 151 programs, 0 failures. QOS corpus: 161 programs,
  0 failures. Both rebuilt with the final compiler at codegenRev 281: every
  program has the same allocation sites and size as the build at 280. The
  pool-reset fix left both byte-identical to the build before it, at 281.
- The QOS corpus was compiled from a fixed tree: `git archive` of qos at
  0121251, with `external/qos-guishell` at ff0119ba. The qos checkout moved
  to c9ae73b during the slice; compiling the moving checkout gave missing
  files and differences that were qos's own.
- The erased pass switched off against on, before its deletion: posix
  byte-identical (151 of 151).
- Benchmarks: all 35 built with the final compiler except
  `tests/bench/workers.fpr`, which has failed to link in every build since
  before this slice (`Bench.start` and `Bench.elapsed` are missing). 19
  timed, best of 5 and of 9 runs, and sim best of 15: outputs and peaks as
  6e.

## What Step 6 still has to do

1. Product twins of loops with planned regions. Loop regions are still
   settled from the plan at emission, on erased Core.
2. The owned-map and list-spine rewrites and the map lookups on typed Core.
   Then `Core.Opt.PairReturns`, `StoredLists` and `NestedReturns` can go,
   with the residue 6e listed: constructor stubs, list literals, one-field
   results, products passed to a function that takes them apart.
3. The 16 functions still kept for a late erased pass, and the vector
   kernel sites, which are rewritten at emission on erased Core.
4. ARC in `LowerTyped`, then the deletions: `Codegen/Lower.hs`,
   `Core/Opt/Pipeline.hs`, the plan-against-erased comparison, and
   `Core.Typed.Erase` if nothing else needs it.

The erased pass also packed a tree that ends in one constructor; the
typed stage takes tuples and records only (`packable`). With the erased
pass switched off the corpus was the same, so no such tree came up. And at
a width that is not packed, an update of a record keeps its cell: the
typed copies do not take one (the erased copies, deleted in 6a, did).

Owed from earlier slices: `ProductParameters` still computes variant
results; bump-refill pools are still planned per destination register;
unreached private copies in the root unit could be dropped after the link
stages.
