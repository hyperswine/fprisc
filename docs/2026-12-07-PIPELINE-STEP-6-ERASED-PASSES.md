# Pipeline consolidation, Step 6, slice 6r: the erased reuse and return passes are deleted

7 December 2026. Branch `pipeline-consolidation`. Eighteenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6q](2026-12-07-PIPELINE-STEP-6-OWNED-LISTS.md). It is slice 7 of
[the owned-maps plan](2026-12-07-PIPELINE-STEP-6-OWNED-MAPS-PLAN.md).

## Result

- The erased optimizer's last two reshaping passes are gone:
  - `Reuse` and `Reuse.ListSpine` (constructor reuse, consuming workers,
    list spines, owned maps and lookup twins on erased Core);
  - the product-return pass of `Core.Opt.PairReturns`.
  Every one of them is made on checked code since slices 6a to 6q
  (`Core.Typed.Reuse`, `ReuseCell`, `OwnedMaps`, `OwnedLists`,
  `MapLookups`, `ProductReturns`, `VariantReturns`).
- What is left of `Core.Opt.Pipeline` is the two rewrites the typed plan
  makes itself: let normalization and string building, for Core still
  lowered from its erased form. `OptimizationOptions` has two fields.
- `Reuse.Analysis` keeps `poolResetters`, the fact typed reuse is given.
  `Core.Opt.PairReturns` keeps `productWorkerWidth`, the naming contract
  of return twins with lowering.
- With no pass that reshapes Core after erasure:
  - `nativeSelect` no longer takes the sets of functions the optimizer
    changed. A function stands on its typed plan unless region placement
    rewrote it;
  - the target no longer carries the linked program's spine builders,
    std/map bodies and pool resetters (`tgtSpineBuilders`,
    `tgtMapBodies`, `tgtPoolResetters`, `tgtPairReturns`), and the
    emission no longer computes them over the whole image for each
    compile;
  - the unit cache key no longer hashes them.
- 2,092 lines deleted, 72 added.
- The emitted code does not change, so codegenRev stays at 290.
- Compile cost: `pos1` allocates 71.58 GB, from 75.75 GB (+3.8% over
  the baseline, from +9.8%).

## Before deleting

A compiler with the two passes switched off, at the same codegenRev,
gave byte-identical code for all 151 posix and 161 QOS programs and for
the nine `tests/bench/apps` programs.

## Verification

- `make unit-tests`: all 60 suites pass. `ReuseCheck` (the erased reuse
  pass) is deleted; `CorePipeline` keeps the pass order, the arity
  checks and the return-twin naming contract; its erased pair-return
  checks went with the pass (typed product returns have
  `TypedProductReturns`).
- posix corpus against slice 6q: all 151 programs byte-identical.
- QOS corpus against slice 6q: all 161 programs byte-identical.
- No function of either corpus is off the typed path.
- Sol checks: 50 run, 0 unexpected outcomes. `compile-budget` passes: pos1
  71.58 GB (+3.7%, peak live +1.1% from +14.7%), hello 2.49 GB (+0.3%),
  std-live 10.28 GB (+6.5%).

## What is left of Step 6

- ARC: the builtin ARC profile is still lowered from erased Core, because
  its ownership operations (`$arc.*`) are written on erased Core.
- The plan-comparison mode (`tgtTypedCompare`, `FPR_TYPED_LOWER_CHECK=1`)
  and the erased lowering entry (`Codegen.Lower`), which go together:
  the comparison needs both lowerings.
