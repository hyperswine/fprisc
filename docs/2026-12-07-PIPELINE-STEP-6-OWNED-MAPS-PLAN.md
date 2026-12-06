# Pipeline consolidation, Step 6: owned maps on typed Core, the plan

7 December 2026. Branch `pipeline-consolidation`. A plan, written before the
work, for the largest piece left of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md).
After [slice 6n](2026-12-07-PIPELINE-STEP-6-LIST-LITERAL-RETURNS.md) every
function still lowered from erased Core on the posix corpus (48) belongs to
it. Nothing here is implemented yet.

## What the erased pass does

`Reuse.ListSpine.consumeListSpines` runs at emission, on erased Core, after
loop regions are written. For a `std/map` (or `std/hashmap`) that starts
from an empty map and is threaded through a loop, every tree node has one
holder. The pass makes private twins that write nodes in place:

| twin | of | what changes |
|---|---|---|
| `$worker.mapown.walk.F` | a tree walker (`insGo`, `altGo`, a callback-specialized copy) | recursive calls go to the twin; `balance`, `node` and the rotations are inlined and their nodes take the cells of the nodes taken apart; a node rebuilt from `t`'s own fields is written over `t`; a single known comparator is called directly or inlined |
| `$worker.mapown.op.F` | a non-recursive map operation (`insert`, `alter` not inlined) | calls the walker twin; the `Map` wrapper is rebuilt over the one consumed |
| `$worker.mapown.loop.F` | a loop that owns a map parameter | calls walker and operation twins, re-enters itself |
| `$worker.mapown.entry.F` | a non-recursive wrapper that hands the map to a loop | calls the loop twin |
| `$worker.mapown.region.F` | a loop-region wrapper | opens the region with the mutating bit |
| `$worker.mapown.cycle.F` | the loop's cold cycle | carries the mutating bit and the written component |

A call site enters a twin when its argument is an owned map: an empty map
(`strings`, `ints`, `empty cmp`), or a local bound to one.

The walker rule for `alter` rests on a contract: a result `(t', 2)` hands
back the tree it was given, so a caller may answer the map it consumed.

## Why it cannot stay

The twins have no typed origin: they are made from erased Core and lowered
by the erased lowering. Step 6 ends with one path, typed Core to LowerTyped,
and with `Reuse`, `PairReturns` and `Core.Opt.Pipeline` deleted. The
optimization is measured (the `treemap` benchmark, `tests/std/map`,
`hashmap`, `ownedmapfold`), so it is ported, not dropped.

## The typed stage

A link stage `Core.Typed.OwnedMaps` ("checked owned maps"), after field
workers and **before** "checked regions". The order matters:

- `insert` is already inlined into the loops, so the walker calls are in
  view.
- A twin loop is an ordinary function when regions are planned, and gets
  its own loop region, inner loop and cycle. No region, loop-in or cycle
  twin is needed.
- Product returns run afterwards and twin the walker twins as they twin any
  function. The erased `home`/`unTwin` rules for return twins go.

The twins are typed closed code, verified as any stage's output, with
`ReuseCell root product` for a node written over a cell.

### Slices

1. **Walker twins for `std/map`.** `insGo`, `altGo` and their
   callback-specialized copies. The twin is added once, to the artifact
   that holds the walker (the erased pass made a copy per using unit).
   `balance`, `node`, `rotRight` and `rotLeft` are inlined from the map
   unit's typed bodies, then cells are assigned: a port of `consumeCells`
   over `Let`, `Match`, `If` and `Construct`. The `alter` contract
   (`contractOk`) is checked on the typed walker.
2. **Operations, loops, entries and call sites.** A port of `mapLoopPlan`
   and the site rule (`ownedMap`). With the stage before regions, tiers 0
   to 2 remain and the region and cycle tiers go.
3. **The mutating bit.** `ReceiveTurns` writes the region's open and the
   cycle calls. For a twin loop it must set `REGION_MUT_BIT` and the
   written component. The twin's name carries the slot of the owned map
   (as `$worker.consume.N.f` carries its slot), and `ReceiveTurns` reads
   it.
4. **The comparator.** As for lookups (slice 6l): a test `$fnIs cmp g`
   where one comparator is a candidate, and callback specialization clones
   the walker twin with `g` inlined. One pointer comparison per operation
   more than the erased twin, which had none.
5. **`std/hashmap`'s trie walkers** (`nodeWith` becomes `nodeSet`).
6. **List spines** (`$worker.spine.*`, `spineE`, cursors): the `sim`
   benchmark.
7. Delete `Reuse.ListSpine`, then `Reuse.hs`, `PairReturns` and
   `Core.Opt.Pipeline` with the comparison scaffolding.

Slices 1 to 3 land together: a walker twin nothing calls changes nothing,
and an interim in which the erased pass calls typed twins would be code to
throw away.

### Verification

The emitted code will differ from the erased twins (names, the comparator
test, twins shared across units), so byte comparison does not apply to the
programs that use owned maps. For those:

- output as in `.expected` for `tests/std/map`, `hashmap`, `ownedmapfold`
  and `examples/ideal/report`;
- the `treemap` benchmarks: time, peak memory and allocation count against
  the erased twins;
- the census: no function lowered from erased Core is left in those
  programs.

Every other program of both corpora must stay byte-identical.

## Risks

- **Regions.** A node written in place in an older region may point at
  data of the loop's region. The mutating bit exists for this. Slice 3 is
  not optional: without it the twins are unsound under loop regions.
- **Soundness of ownership.** The erased rules are path-sensitive (the map
  is consumed at most once on a path; after that it may be named only as
  the result of the "nothing changed" branch). The typed port keeps each
  rule; none is relaxed.
- **Size.** The erased pass is about 1,000 lines. The typed stage will be
  of that order.
