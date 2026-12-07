# Pipeline consolidation, Step 6, slice 6b: updates of local records on typed Core

6 December 2026. Branch `pipeline-consolidation`. Second slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6a](2026-12-06-PIPELINE-STEP-6-LOCAL-PRODUCTS.md).

## Result

- `Core.Typed.LocalProducts` now also takes apart a record that is written in
  place and then updated (`{ r | f = v }`). The update becomes one record of
  the fields and the replacements.
- `adapt`, in the QOS shell's input adapter, is no longer kept on the erased
  lowering for reuse. Functions kept for reuse: posix 0, QOS 7 -> 0.
- posix allocation sites 90,103 -> 90,101. `model` in
  `examples/printer-host.fpr` and an inlined `response` (`std/http`) each
  build one record fewer. QOS stays at 173,776.
- Both corpora compile with 0 failures. Emitted assembly: posix 17,581,257
  -> 17,581,155 lines, QOS 23,327,129 -> 23,327,031.

## Why `adapt` was kept

Slice 6a removed the erased `LocalProducts` and left `adapt` with the same
allocation count, but kept on the erased lowering for reuse. Its body updates
a record that an inlined `init` writes in place:

```
m = init ...;        # inlined: a record written in place
{ m | keys = ... }
```

Erasure gives the update a cell of its own (`rec`). The erased reuse pass
found that cell and wrote the update over it, which typed reuse does not do.
Before 6a, the erased `LocalProducts` had taken the record apart first.

The typed stage now does that on checked code. Two forms:

- **The record in a local** (`let m = { .. } in .. { m | f = v } ..`). The
  update is one of the reads that let the local be taken apart (`readOnly`).
  It becomes a record of the field locals and the replacements.
- **The update's base written in place**, behind lets and entry ticks (the
  inlined `init`). Each field is evaluated into a local in field order, as the
  record would have been, and the result is a record of those locals and the
  replacements.

Erasure evaluates a record's fields and an update's replacements in field-name
order. The rewrite keeps that order. A replaced field is still evaluated where
the record was.

Only planned updates (`PlannedUpdate`) reach the stage. Closing refuses an
unplanned `RecordUpdate`, so the stage has no case for one. The plan must have
exactly one branch over the record's own fields, with no nested update.

## What differs

Against slice 6a (`becc8fdf`), same corpus lists. The two posix sites are the
only change in allocation. Unit file names carry a hash of the compiler
build, so two builds never give byte-identical output files. `wc.fpr`, for
example, is the same once that hash is removed. The census script now removes
it before it hashes a program's assembly.

## Verification

- `make unit-tests`: all suites pass. `TypedLocalProducts` adds two checks:
  - an update of a record in a local that is taken apart (no update left,
    one record);
  - an update whose base is a record written in place (one record).
- Sol checks (`tests/run.sol --jobs 5`): 50 run, 0 unexpected outcomes.

## What Step 6 still has to do

The typed lowering census over the posix corpus after this slice
(functions lowered from erased Core, and why):

| kept because | posix | QOS |
|---|---|---|
| the erased optimizer made it call a `$worker.` (return twins, mostly variant returns) | 757 | 9 |
| changed by a late erased pass (`optimized`) | 19 | 0 |
| reuse | 0 | 0 |

Most of the posix `worker` functions call a variant-return twin
(`$worker.retN.$variant.*`, `Core.Opt.VariantReturns`): a function that answers
a small sum (an `Option`, a `Result`) answers its tag and fields in registers,
including through a call region's exit. That is the next slice. After it:
nested returns and stored lists (`Core.Opt.NestedReturns`,
`Core.Opt.StoredLists`), loops with planned regions, `LocalPacks`, the reuse
pass's spines and owned maps, then ARC in `LowerTyped` and the deletions.
