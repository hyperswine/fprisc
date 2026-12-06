# Pipeline consolidation, Step 6, slice 6p: trie walker twins on typed Core

7 December 2026. Branch `pipeline-consolidation`. Sixteenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6o](2026-12-07-PIPELINE-STEP-6-OWNED-MAPS.md). It is slice 5 of
[the owned-maps plan](2026-12-07-PIPELINE-STEP-6-OWNED-MAPS-PLAN.md).

## Result

- An owned `std/hashmap` is now written in place by twins made on typed
  Core, as an owned `std/map` is since slice 6o.
  `Core.Typed.OwnedMaps.trieWalkerTwin` makes the twin of a trie walker
  (`insGo`, `altGo`, a copy specialized to its callback):
  - `(nodeWith n i t c2, d)` in tail position, a copy of the node with
    one child replaced, becomes `(nodeSet i t c2, d)`: a store into the
    node;
  - a `Tip` or `More` built in the arm that has shown the tree to be one,
    from fields that do not name the tree, is written over it;
  - the walker's calls of itself go to the twin. A copy specialized to
    its first step calls the general walker's twin (two tiers).
- The operation, loop and entry twins and the call sites are those of
  slice 6o: both modules have a `Map` wrapper of the same shape. Two
  things were widened for `std/hashmap`:
  - the module is known by its `insGo` and `pair` (a program that only
    inserts has no `altGo`);
  - an empty map may take several functions (`empty hash cmp`).
- No function of the posix or QOS corpus is lowered from erased Core any
  more, or kept off the typed path for calling an erased worker: 8 -> 0
  on posix (QOS was at 0).
- The typed stage reaches a loop the erased pass did not:
  `tests/bench/apps/treemap_hashmap` goes from 0.35 s to 0.26 s user and
  from 482 MiB to 141 MiB peak memory on this Mac, with the same output.
- codegenRev 289.

## What makes the store sound

The rules are those of the erased `trieWalkerPlan`, on typed Core:

- the tree is only matched, read by number (`nodeGet i t`), answered
  whole as the first field of a tail tuple, or copied by `nodeWith` as
  the first field of a tail tuple;
- a child read by number is used once, as the tree of one call of a
  twin; the tuple that call answers is used once, and its tree is used
  once: stored at the number the child was read at. No subtree ends up
  under two parents;
- a pattern on the tree binds no subtree (a field of the tree's own
  type).

One rule is stricter than the erased pass. A walker that answers its tree
whole after a call (`if d == 2 then (t, 2)`) drops what the call
answered. That is only right if the call wrote nothing below. So such a
walker, and every walker it calls, must keep the `alter` contract: a
result that writes says anything but 2. The erased pass did not ask.

## Verification

- `make unit-tests`: all 60 suites pass. `TypedOwnedMaps` has new checks
  on a hand-built trie walker: the twin and its slot, `nodeSet` for
  `nodeWith`, the `Tip` written over the tree, a child stored at another
  number, an answered tree used twice, and the contract.
- posix corpus against slice 6o: 150 of 151 programs byte-identical, 0
  failures. `tests/std/hashmap` differs and gives its `.expected` output.
- QOS corpus against slice 6o: all 161 programs byte-identical, 0
  failures.
- Sol checks: 50 run, 0 unexpected outcomes. `compile-budget` passes:
  pos1 75.75 GB (+9.8%), as in slice 6o.

## What is left of Step 6

- List spines (`$worker.spine.*`, `spineE`, cursors): only the `sim`
  benchmark uses them, and no corpus program.
- The deletions: `Reuse.ListSpine`, `Reuse`, `PairReturns`,
  `Core.Opt.Pipeline` and the comparison scaffolding.
- ARC in LowerTyped, and the erased lowering entry.
