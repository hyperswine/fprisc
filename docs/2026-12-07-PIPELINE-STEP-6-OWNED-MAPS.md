# Pipeline consolidation, Step 6, slice 6o: owned maps on typed Core

7 December 2026. Branch `pipeline-consolidation`. Fifteenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6n](2026-12-07-PIPELINE-STEP-6-LIST-LITERAL-RETURNS.md). It carries
out slices 1 to 3 of
[the plan](2026-12-07-PIPELINE-STEP-6-OWNED-MAPS-PLAN.md).

## Result

- A `std/map` that starts empty and is threaded through a loop is now
  written in place by twins made on typed Core and lowered from typed
  plans. Until now the twins were made at emission from erased Core
  (`Reuse.ListSpine`) and lowered by the erased lowering.
- `Core.Typed.OwnedMaps` is a link stage ("checked owned maps") after
  field workers and before regions. It makes four kinds of twin:

  | twin | of | what changes |
  |---|---|---|
  | `$worker.mapown.walk.F` | a tree walker (`insGo`, `altGo`, a copy specialized to its callback) | self calls go to the twin; `balance`, `node` and the rotations are inlined and their nodes take the cells of the nodes taken apart; a node rebuilt from the tree's own fields is written over it |
  | `$worker.mapown.op.S.F` | a map operation that is not a loop | calls the walker twin; the `Map` wrapper is rebuilt over the one consumed |
  | `$worker.mapown.loop.S.F` | a loop that owns the map in parameter `S` | calls walker and operation twins, re-enters itself |
  | `$worker.mapown.entry.S.F` | a function that hands the map to a loop or operation | calls their twins |

  A twin is added once, to the artifact that holds the function. The
  erased pass made a copy per using unit.
- A call site enters a twin when its map argument is an empty map
  (`strings`, `ints`, `empty cmp`) or a local bound to one, and its later
  arguments are atoms.
- With the stage before regions, a twin loop is an ordinary function when
  regions are planned. The erased `region` and `cycle` twins have no
  typed counterpart. The region of a twin loop carries the mutating bit
  and the written component: `Core.Region.Syntax.mutationBits` reads the
  slot from the twin's name, and both the typed lowering and the erasure
  write it into the region's sequence word.
- No call region is put around a call of a twin (`ReceiveTurns`): the
  map's cells may be older than such a region.
- posix corpus:
  - functions kept off the typed path (lowered from erased Core, or kept
    because they call an erased worker): 53 -> 8. The 8 are the trie
    twins of `tests/std/hashmap` and their callers (plan slice 5).
  - `tests/std/map`, `ownedmapfold` and `examples/ideal/report` have none
    left.
- codegenRev 288.

## Rules kept, and two that are stricter

The erased rules are ported one for one: the map is consumed at most once
on a path; after that it may be named only as the result of the "nothing
changed" branch of a walker that keeps the `alter` contract (a result
`(t', 2)` hands back the tree it was given); the `Map` wrapper is rebuilt
only around a tree a walker twin answered, or around `Leaf`. Two rules are
stricter than the erased pass:

- A walker that answers its tree whole must keep the contract, whoever
  calls it.
- In a loop's call of itself, the map argument must be the map or the map
  rebuilt. The erased pass also took other owned expressions.

One rule is different. The erased pass refused a site when a later
argument might reset the allocation pool. The region plan is not known
before regions, so the typed stage asks that later arguments be atoms.

## Two programs the erased pass left alone

The typed stage also twins `examples/report.fpr` (a loop over `Map.update`)
and `examples/wasm/calc.fpr` (an `insert` into an empty map). Both give the
same output as before, and `report` writes the same JSON on two
directories.

## Verification

- `make unit-tests`: all 60 suites pass. `TypedOwnedMaps` is new: walker,
  `balance` inlining, loop, operation, `alter` contract, sites and
  `mutationBits`, on hand-built typed Core.
- posix corpus against slice 6n: 145 of 151 programs byte-identical, 0
  failures. The six that differ are the four owned-map programs and the
  two above.
- QOS corpus against slice 6n: all 161 programs byte-identical, 0
  failures.
- Output as in `.expected` for `tests/std/map`, `hashmap` and
  `ownedmapfold`; `tests/bench/apps/treemap` as in `expected/treemap.out`.
- `treemap` on this Mac, erased twins against typed twins: 0.31 s -> 0.27 s
  user, peak memory 45.9 MiB -> 29.1 MiB. `treemap_hashmap` (still the
  erased trie twins) does not change: 0.35 s, 482 MiB.
- Sol checks: 50 run, 0 unexpected outcomes. `compile-budget` passes: pos1
  75.75 GB (+9.8%, slice 6n +9.5%), hello 2.61 GB (+5.4%), std-live
  10.47 GB (+8.4%). The margin is 10%. The stage first makes one summary
  per body (what it calls, whether it names an empty map) and asks every
  later question of it; without that pos1 was at +10.4% and the check
  failed.

## What is left

- The comparator test for walker twins (plan slice 4), if a measurement
  asks for it: the typed twins call the comparator through the map, as
  the untwinned walkers do.
- `std/hashmap`'s trie walkers (slice 5), list spines (slice 6).
- Then the deletions: `Reuse.ListSpine`, `Reuse`, `PairReturns`,
  `Core.Opt.Pipeline` and the comparison scaffolding; ARC in LowerTyped;
  the erased lowering entry.
