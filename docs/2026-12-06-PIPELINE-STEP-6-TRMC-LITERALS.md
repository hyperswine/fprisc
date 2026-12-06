# Pipeline consolidation, Step 6, slice 6i: list literals taken apart after TRMC

6 December 2026. Branch `pipeline-consolidation`. Ninth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6h](2026-12-06-PIPELINE-STEP-6-CAPTURED-ENTRIES.md).

## Result

- `List.append [a, b, c] rest` is inlined, and TRMC
  (`Core.Typed.Trmc.appendBuild`) writes the append as a case over the
  local that holds the first list: `Nil` answers `rest`, `Cons h t` builds
  the first cell and lets the worker copy `t`. When the first list is a
  literal, that case has a known answer, but the typed case of known
  constructor ran before TRMC, and it did not know list literals.
- The erased optimizer decided the case and twinned the constructor stub
  `Cons` (`$worker.ret2.Cons`), so that the literal's first cell was never
  built. Each function with such an append was lowered from erased Core.
- Now a function where TRMC built an append gets the case of known
  constructor once more (`Core.Typed.CaseKnown.caseKnownAfterTrmcClosed`,
  called from `Core.Typed.Pipeline.trmcPrograms`). Two things are known
  there that the earlier runs leave alone:
  - a list literal is a constructor: `[x, y]` is `Cons x [y]`, and `[]` is
    `Nil`;
  - a local bound to a constructor or a list literal whose fields are not
    all locals or literals, and read only as the scrutinee of cases (through
    the locals bound to it), first gets a local per such field, evaluated
    where the value was, in field order.

  The case then selects the `Cons` arm, the local is no longer read, and the
  first cell is not built. The rest of the literal is built, and the worker
  copies it, as before. Nothing changes in a function where no case is
  resolved.
- It is gated as the other two runs of the case of known constructor are
  (`Compiler.Compile.Link`: off with `cgCaseKnown` off, and on ARC and
  builtin targets without type specialization).
- posix corpus:
  - functions lowered from erased Core: 223 -> 185;
  - functions kept because they call a worker an erased pass made:
    116 -> 93;
  - return twins made by the erased `PairReturns`: 48 -> 32. Of the 17
    `Cons` twins, 15 go;
  - allocation sites in the program text: 90,503 -> 90,490.
- Seven programs change: `examples/inventory`, `pos1` and `printer-host`,
  and `tests/std/browserconsole`, `clientcalc`, `keyedlistfold` and
  `livemetrics`. Each has as many allocation sites as before or fewer (up
  to 3 fewer) and less code (50 to 228 bytes).
- In `printer-host` the erased twin of the camera service's `handshake`
  goes too. `handshake` was lowered from erased Core only because of its
  list literals. Its one call, in `h264Worker`, is under a call region,
  where a typed twin has no site, so that call now builds the pair
  `handshake` answers: one pair for each camera connection.
- codegenRev 282 -> 283.

## Verification

- `make unit-tests`: all 58 suites pass. `OptRegression` has seven new
  checks (`caseKnownListLiteral`): a literal read by a case through an
  alias is taken apart and no case is left; when only its head is read, no
  cell of it is built, and a trap in the head stays; the runs before TRMC
  leave literals alone; a literal also read whole is left alone; when the
  tail is read, the tail is still built. `RegionInterfaces` passes the new
  argument of `trmcNativePrograms`.
- posix corpus, at codegenRev 281 against slice 6h: 144 programs
  byte-identical, the seven above changed, 0 failures.
- The four `tests/std` programs that changed, built and run: output as in
  their `.expected`.
- QOS corpus, at codegenRev 281 against slice 6h: all 161 programs
  byte-identical, 0 failures.
- Benchmarks: the 34 that link have code sections identical to slice
  6h's; `tests/bench/workers.fpr` does not link, as before.
- Sol checks: 50 run, 0 unexpected outcomes.

## What is left of the erased return twins

The 32 twins the erased pass still makes on the posix corpus:

- 4 for list literals, in `examples/printers` and `printer-host`: a `Cons`
  twin and `stopSource` in `std/browser` in each. `stopSource` answers a
  list literal from both arms of a test. Taking them on typed Core needs a
  list literal read as the constructor `Cons` by typed product returns, and
  a site whose `Nil` arm is dropped because the answer is always a `Cons`.
- 15 for walkers of planned loop regions: `namedAtoms` in `std/view` (6),
  and the twins of the erased owned-map walkers `$worker.mapown.walk.*`
  (9). Typed product returns leave planned loop members out (slice 6a).
- 5 one-field wrappers (`ret1`), in `examples/ideal/buffer`,
  `tests/std/mqtt`, `mqttpump` and `ownedmapfold` (2). The erased pass
  answers the field in the ordinary value convention, so the twin's type is
  not the function's. Typed product returns start at two fields.
- 8 others: `tickRecords`, `tickCols` and `tickCaptured` in `swarm`,
  `save`, `delete`, `password` and the field worker of `addMember` in
  `inventory`, and `slice` in the wasm actors. `delete` calls the erased
  twin of `toast`, which answers a pair whose second field is a list of one
  element; typed product returns do not twin `toast`.
