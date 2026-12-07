# Pipeline consolidation, Step 6, slice 6h: product twins of code entries with captures

6 December 2026. Branch `pipeline-consolidation`. Eighth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6g](2026-12-06-PIPELINE-STEP-6-STORED-NESTED.md).

## Result

- Typed product returns (`Core.Typed.ProductReturns`) now take a code
  entry that keeps values of its caller: a code entry with captures. Join
  points with captures have been taken since slice 6e; code entries were
  taken only when they had none.
- Callback specialization (`Core.Typed.Callback`) makes such entries. It
  copies a walker into the function that calls it, with the callback's
  values as captures. In `tests/std/mutmap.fpr`, `$typed.mono.step.8` has
  2 captures and 3 parameters and answers a pair.
- A call of a code entry hands it its captures (`CodeCall k captures
  arguments`). The twin `$worker.retN.$typed.mono...` has the entry's
  captures, in the same order. A site, and a twin's call in result
  position, hands the twin the captures it handed the entry (`callOf`).
- Lowering needed no change. Erasure writes a code entry as a function
  whose first parameters are its captures, and a call as one with the
  captures first, so the twin answers in registers as any other twin does.
- posix corpus:
  - functions lowered from erased Core: 265 -> 223;
  - functions kept because they call a worker an erased pass made:
    144 -> 116;
  - return twins made by the erased `PairReturns`: 62 -> 48. The 14 that
    went are all the `$typed.mono` ones.
- Five programs change: `tests/std/fixedmap`, `map`, `mutmap` and
  `ownedmapfold`, and `hashmap`. In `hashmap` typed product returns make two
  twins the erased pass never made (`$typed.mono.main.29` and `.57`): 24
  allocation sites more in the program text, the copies of the walkers.
  The originals stay emitted. Its output and peak memory (188 MB) are
  unchanged.
- codegenRev 281 -> 282.

## Verification

- `make unit-tests`: all 58 suites pass. `TypedProductReturns` has four
  new checks: such an entry is admitted, a call that hands it its captures
  is a site, its twin is a code entry with the same captures, and the site
  hands the twin those captures.
- posix corpus, at codegenRev 281 against slice 6g: 146 programs
  byte-identical, the five above changed, 0 failures.
- The five programs that changed, built and run: output as in their
  `.expected`.
- QOS corpus, at codegenRev 281 against slice 6g: all 161 programs
  byte-identical, 0 failures.
- Benchmarks: the 34 that link have code sections identical to slice
  6g's; `tests/bench/workers.fpr` does not link, as before.
- Sol checks: 50 run, 0 unexpected outcomes.

## What is left of the erased return twins

The 48 twins the erased pass still makes on the posix corpus:

- 19 for list literals. 17 are twins of the constructor stub `Cons`: a
  list literal bound to a local whose first cell is taken apart later.
  TRMC writes that test: an inlined `List.append` of a literal becomes a
  `case` over the literal's local, after the stages that would take it
  apart (`CaseKnown`, `LocalProducts`). Erased normalization decides the
  test, and the erased pass twins `Cons`. The other two are `stopSource`
  in `std/browser`, which answers a list literal.
- 15 for walkers of planned loop regions: `namedAtoms` in `std/view` (6),
  and the twins of the erased owned-map walkers `$worker.mapown.walk.*`
  (9, `insGo` among them). Typed product returns leave planned loop
  members out (slice 6a).
- 5 one-field wrappers (`ret1`). The erased pass answers the field in the
  ordinary value convention, not in registers, so the twin's type is not
  the function's. Typed product returns start at two fields.
- 9 others: `tickRecords`, `tickCols` and `tickCaptured` in `swarm` (two
  of them also reshaped by a late erased pass), `save`, `delete`,
  `password` and the field worker of `addMember` in `inventory`,
  `handshake` in the camera service (its call is under a call region,
  where a twin is not a site), and `slice` in the wasm actors.

Typed variant returns (`Core.Typed.VariantReturns`) take neither join
points nor code entries with captures. No erased pass is left behind
them, so that would be a new optimization, not a consolidation.
