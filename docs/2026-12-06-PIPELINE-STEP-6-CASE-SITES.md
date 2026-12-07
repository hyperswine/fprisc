# Pipeline consolidation, Step 6, slice 6d: product-return sites through `case`

6 December 2026. Branch `pipeline-consolidation`. Fourth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6c](2026-12-06-PIPELINE-STEP-6-VARIANT-RETURNS.md).

## Result

- Typed product returns (`Core.Typed.ProductReturns`) now also redirect a
  call whose result a `case` takes apart, and a record result read only by
  its fields. Until now only a pattern binding (`(q, r) = divmod x y`) was a
  site. Most code writes `case f x of (a, b) -> ...`, so most twins were
  still made by the erased `PairReturns`.
- Two later passes recognised a function's recursion by its name. A
  function whose own recursive call now goes to its twin looked
  non-recursive to them. Both now count a call of a return twin as a call
  of the function itself (see below).
- posix, against the slice's base:
  - functions kept on erased Core because the erased optimizer made them
    call a `$worker.`: 572 -> 220;
  - erased product twins of ordinary functions: 290 -> 107;
  - 0 failures; allocation sites 89,550 -> 89,759; emitted assembly
    17,507,465 -> 17,532,818 lines (+0.14%; see "What differs").
- QOS: all 161 programs byte-identical to slice 6c, with the build hash in
  unit names taken out. QosApp makes no product returns.
- Benchmarks: the same output and the same peak memory; times within
  noise (best of 5, 0.95 to 1.05 of the base).
- `Core.Opt.PairReturns` stays. Its last large job is the owned-map
  walkers of `std/map` (see "Why PairReturns stays").

## Sites

A call `f x` of a function admitted for product returns is redirected to
`$worker.retN.f` where its answer is only taken apart:

- `(a, b) = f x` (as before);
- `case f x of (a, b) -> ...`, where every arm's pattern is the product's
  shape or `_`;
- `let t = f x in ...` where `t` is read only as the scrutinee of such
  arms, or, for a record, only by its fields (`t.a`). Aliases of `t` count
  as `t`. `t` must not be captured by a closure, passed to a call or a join
  point, or written over by reuse. Closure conversion (`Core.Typed.Close`)
  turns `case f x of ...` into this form: a `let` of a temporary, then a
  `case` over it.

This is the rule `Core.Typed.VariantReturns` already used for sums, with
the product's shape in place of constructor tests. A pattern that binds the
value whole (`p@(a, b)`, or a variable) is not a site. Lowering needed no
change: the call of a twin binds its registers as a product, and the
`case` reads them as a pattern binding does.

## Two passes that named the function

Both broke on the first corpus run, and both had the same cause. With
`case` sites, `insGo k v l` inside `insGo` becomes a call of
`$worker.ret2.insGo`, and only the twin calls itself.

- **Owned maps** (`Reuse.ListSpine`, erased). The walker plan for
  `std/map`'s roots finds a walker's recursive calls by name. `insGo` no
  longer called `insGo`, so no owned-map walker was made for it. A call of
  a walker's return twin is now a call of the walker, and becomes the
  walker twin's call.
- **Tick batching** (`Codegen.Placement`). Ticks are batched only in a
  recursive function. `history.2` in `tests/std/hashmap` lost its batching
  and kept 41 inlined tick saves. A function and its return twins
  (`$worker.retN.f`, `$worker.retN.$variant.f`) are now one family: a call
  of any member is a self call.

## What differs

| erased-only functions, posix | base | 6d |
|---|---|---|
| kept for a `$worker.` call | 572 | 220 |
| kept for a late erased pass (`optimized`) | 29 | 29 |
| product twins of ordinary functions | 290 | 107 |
| product twins of monomorphic copies (`$typed.mono`) | 42 | 18 |
| product twins of join points | 25 | 25 |
| product twins of field workers | 10 | 6 |
| product twins of owned-map walkers | 9 | 9 |
| owned-map walkers (`$worker.mapown`) | 34 | 34 |
| map lookups (`$worker.maplookup`) | 22 | 22 |

44 of 151 programs are byte-identical. One program has fewer allocation
sites (`keyedlistfold`, 400 -> 393), 27 have more. The largest rise is
`tests/std/hashmap.fpr`, 533 -> 615. The new sites are in twins, not in
new allocations:

- A twin is a copy of its function. `std/hashmap`'s `altGo` and its copies
  for a known `f` (`$typed.mono.main.20` and five more) now have typed
  twins, because `alter` and `altGo` itself take the answer apart with a
  `case`. The originals have no callers left but are still emitted: a
  module unit keeps every definition for its importers, and nothing drops
  an unreached copy in the root unit. That accounts for most of the rise.
- Bump-refill pools dissolve where a function's registers change, as in
  slice 6c.

Peak memory of `tests/std/hashmap` went from 213.5 MB to 199.3 MB (the
same in two measurements), with the same output and no change in time.

## Why PairReturns stays

The plan was to delete `Core.Opt.PairReturns` once typed product returns
covered `case` sites and loops. It cannot go yet. The owned-map rewrite
(`Reuse.ListSpine.consumeListSpines`, erased) makes `std/map`'s walkers
(`$worker.mapown.walk.insGo` and others), and only the erased pass twins
them. In a build without the erased pass, `treemap`'s peak memory went
from 46 MiB to 346 MiB. The owned-map rewrite has to move to typed Core
first.

Of the 107 plain twins still made by the erased pass, these causes are
known:

- a result that comes through a join point: clause functions with guards,
  such as `inventory`'s commands (`runW`, `renameCmd`, ...). The join
  point's own twin is among the 25 join twins;
- a function only erased Core has, such as the constructor stub `Cons`
  (8 twins);
- a result of one field (`$worker.ret1.tally`, `adjust`): typed product
  returns start at two.

The rest (`std/store`'s and `std/kvlog`'s `load`, `loadLines`,
`framesGo`, `std/mqtt`'s `down`, `std/http`'s readers, ...) are not
classified yet.

## Verification

- `make unit-tests`: all 58 suites pass. `TypedProductReturns` adds seven
  checks: a `let` read only as a `case`'s scrutinee is a site, and its call
  becomes the twin's; an alias of the local, with a wildcard arm; a `case`
  over the call itself; a local also read whole in an arm, and a pattern
  that binds the value whole, are not sites; a record read by its fields
  is a site.
- Sol checks (`tests/run.sol --jobs 3`): 50 run, 0 unexpected outcomes;
  std golden 64 cases and conformance 29 cases, 0 failed.
- posix corpus: 151 programs, 0 failures. QOS corpus: 161 programs, 0
  failures, all byte-identical to the 6c build (build hash taken out).
- Benchmarks (best of 5, while nothing else ran): the same output and the
  same peak memory as the base build.

## What Step 6 still has to do

1. Product twins of join points, then of loops with planned regions.
2. The owned-map and list-spine rewrites and the map lookups on typed
   Core; after that `Core.Opt.PairReturns`, `StoredLists` and
   `NestedReturns` can go.
3. `LocalPacks`, and the 29 functions changed by a late erased pass
   (`optimized`).
4. ARC in `LowerTyped`, then the deletions: `Codegen/Lower.hs`,
   `Core/Opt/Pipeline.hs`, the plan-against-erased comparison, and
   `Core.Typed.Erase` if nothing else needs it.

Owed from earlier slices: `ProductParameters` still computes variant
results, and bump-refill pools are still planned per destination register.
New: unreached private copies in the root unit could be dropped after the
link stages.
