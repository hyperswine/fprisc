# Pipeline consolidation, Step 6, slice 6j: one-field return twins on typed Core

6 December 2026. Branch `pipeline-consolidation`. Tenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6i](2026-12-06-PIPELINE-STEP-6-TRMC-LITERALS.md).

## Result

- A function whose every result is one constructor of one field (`Some x`,
  `Ok x`, `Box x`) or a record of one field builds a cell only for its
  caller to take it apart. The erased `PairReturns` twinned such functions
  (`$worker.ret1.NAME`): the twin answers the field as any function answers
  a value. Typed product returns (`Core.Typed.ProductReturns`) started at
  two fields, so each function that called such a twin was lowered from
  erased Core.
- Typed product returns now take one field too (`Core.Typed.Pipeline`
  admits widths 1 to the target's register count). The twin has the name
  the erased pass gave it, `$worker.ret1.NAME`, and lowering still knows no
  such name: the twin is an ordinary function whose type is the field's.
  - Its body (`unwrapResults`) gives the field of each result written in
    place, which still evaluates where it did. A jump to a join or a call
    in result position goes to that entry's one-field twin, and a failure
    stays one, at the field's type. Any other result, a call under a region
    or a call of a function whose twin is not there yet, is taken apart
    where it is, by a pattern binding of the field.
  - A function is admitted only when the field's type is known at the
    result's type (`FieldWorkers.fieldsAt`).
- A site (`unwrapSite`):
  - a pattern binding of the call binds what its field pattern binds;
  - a `case` over the call matches the field. An arm of another
    constructor of the type (`None`, `Err`) never runs, and goes; a `case`
    with no arm left is not a site;
  - a local bound to the call and read only by its field or by such cases
    holds the field, and its reads read it.
- posix corpus:
  - functions lowered from erased Core: 185 -> 176;
  - functions kept because they call a worker an erased pass made:
    93 -> 89;
  - return twins made by the erased `PairReturns`: 32 -> 27. The five
    `ret1` twins all go;
  - allocation sites in the program text: 90,490 -> 90,493.
- Six programs change: `examples/ideal/buffer`, `tests/std/mqtt`,
  `mqttpump` and `ownedmapfold`, where the erased `ret1` twins were, and
  `tests/std/cameraframe` and `preconditions`, where typed product returns
  make a twin the erased pass did not: `$worker.ret1.$typed.mono.conn.0`
  and `$worker.ret1.$typed.mono.opened.0`, specializations of
  `std/transport`'s `open` whose answer is always `Ok`. Every call now
  goes to the twin, which does not build the `Ok` cell. The original stays
  emitted as a static closure object, as every twinned function's does:
  those are the three allocation sites more.
- codegenRev 283 -> 284.

## Verification

- `make unit-tests`: all 58 suites pass. `TypedProductReturns` has 16 new
  checks: a one-field constructor is admitted from width one and not from
  two; the twin answers the field, at the field's type, a failure
  included; a pattern binding, a `case` whose other arms are of other
  constructors, and a local read only by cases are sites, and each binds
  or matches the field after the redirection; a `case` with no arm left is
  not a site; a forwarding twin takes its callee's answer apart until the
  callee's twin is there, and then calls it; a result under a region is
  taken apart where it is; a record of one field read by its field is a
  site.
- posix corpus, at codegenRev 281 against slice 6i: 145 programs
  byte-identical, the six above changed, 0 failures.
- The five `tests/std` programs that changed, built and run: output as in
  their `.expected`. `examples/ideal/buffer` prints what it printed with
  slice 6i.
- QOS corpus, at codegenRev 281 against slice 6i: all 161 programs
  byte-identical, 0 failures.
- Benchmarks: the 34 that link have code sections identical to slice
  6i's; `tests/bench/workers.fpr` does not link, as before.
- Sol checks: 50 run, 0 unexpected outcomes.

## What is left of the erased return twins

The 27 twins the erased pass still makes on the posix corpus:

- 4 for list literals, in `examples/printers` and `printer-host` (slice 6i).
- 15 for walkers of planned loop regions: `namedAtoms` in `std/view` (6),
  and the twins of the erased owned-map walkers `$worker.mapown.walk.*`
  (9).
- 8 others: `tickRecords`, `tickCols` and `tickCaptured` in `swarm`,
  `save`, `delete`, `password` and the field worker of `addMember` in
  `inventory`, and `slice` in the wasm actors.

The typed and erased reuse passes leave every `$worker.ret` function alone
(`Core.Typed.Reuse`, `Core.Opt.Reuse`). A one-field twin is an ordinary
function, so reuse could take it; the erased `ret1` twins had none either.
