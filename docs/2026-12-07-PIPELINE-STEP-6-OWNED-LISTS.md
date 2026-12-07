# Pipeline consolidation, Step 6, slice 6q: owned lists on typed Core

7 December 2026. Branch `pipeline-consolidation`. Seventeenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6p](2026-12-07-PIPELINE-STEP-6-TRIE-WALKERS.md). It is slice 6 of
[the owned-maps plan](2026-12-07-PIPELINE-STEP-6-OWNED-MAPS-PLAN.md): the
list spines.

## Result

- A list that a loop maps over and hands to its own next turn is written
  in place by twins made on typed Core:

      run n ps = if n <= 0 then ps else run (n - 1) (List.map move ps)

  `Core.Typed.OwnedLists` is a link stage ("checked owned lists") after
  owned maps and before regions. After inlining and TRMC, `List.map move`
  is a starter `S xs seed` and a list builder `B xs root cursor`, both
  code of `run`. The stage makes three twins, private code of the same
  function:
  - `$worker.spine.cursor.B`, the builder: the new cell is written over
    the cell of `xs` it has just read (`ReuseCell xs (Cons v Nil)`), and
    the new element over the old one when it is a record or tuple of the
    old element's closed type and the step only reads the old element by
    field;
  - `$worker.spine.map.S`, the starter: the same for its first cell;
  - `$worker.spine.loop.I.run`, the loop: every call of itself is a tail
    call that hands `S p Nil` for its list parameter `p` (slot `I`), and
    nothing else on the way to one names `p`.
- A site is a call of the loop whose list argument is `S _ Nil`: the
  list is new, and so are its elements. The loop's own call of itself is
  one. So the first turn copies and every later turn writes in place.
- The twin loop's region carries the mutating bit and the list's
  component, by its name, as an owned map's loop does
  (`Core.Region.Syntax.mutatedSlot`). No call region goes around a call
  of a twin (`ReceiveTurns`). The builder proof (`Core.Typed.TrmcProof`)
  takes a cell written over another as a new cell.
- `tests/bench/apps/sim` uses the typed twins; the erased
  `$worker.spineE.*` twins of `Reuse.ListSpine` no longer apply to it.
  On this Mac: 0.17 s -> 0.15 s user, 4.6 MiB -> 6.1 MiB peak (ceiling
  16 MB), same output. The memory is one copy of the list: the erased
  pass knew `gen`'s result as new and wrote in place from the first
  turn; the typed stage copies on the first turn.
- codegenRev 290.

## What makes the stores sound

- The cell: the step has read the head and the tail of `xs` (the pattern
  binds them) before it builds the cell, and names `xs` nowhere else. The
  tail is named once after the cell, as the list of the next step.
- The element: the starter and the builder each build it, a product that
  reads the old element, held by the cell alone. So an owned list's
  elements are its own. The old element is read only by field, before
  the new one is built, and is not named after it.
- Nothing a step evaluates names the list, the tail, the root or the
  cursor.
- The loop: on a path to a call of itself, only the starter's call names
  the list. Paths that end otherwise (the list answered) take nothing
  apart.

## Not ported

Nothing measured uses these shapes of the erased pass, and no program of
either corpus had an erased spine twin:

- accumulator traversals (`revOnto`, `reverse`) and builders whose
  elements are moved, not built;
- loops and sites outside the function that holds the builder;
- a site whose list is new for another reason (the result of a function
  that only builds, as `gen` above).

## Verification

- `make unit-tests`: all 61 suites pass. The new `TypedOwnedLists` builds
  the loop, starter and builder by hand and checks: the one site, the
  three twins and what they call, the two stores, the builder proof on
  the twin, the region bits, and five shapes that get no twin or no
  element store.
- posix corpus against slice 6p: all 151 programs byte-identical, no
  function off the typed path.
- QOS corpus against slice 6p: all 161 programs byte-identical, no
  function off the typed path.
- `tests/bench/apps`: format, records, treemap, treemap_mutmap,
  treemap_hashmap, sim and sim_vector give their expected output.
- Sol checks: 50 run, 0 unexpected outcomes. `compile-budget` passes: pos1
  75.75 GB (+9.8%), hello 2.61 GB (+5.4%), std-live 10.47 GB (+8.4%).

## What is left of Step 6

The deletions: `Reuse` with `Reuse.ListSpine`, `PairReturns`,
`Core.Opt.Pipeline` and the plan-comparison scaffolding
(`tgtTypedCompare`); ARC in LowerTyped; the erased lowering entry.
