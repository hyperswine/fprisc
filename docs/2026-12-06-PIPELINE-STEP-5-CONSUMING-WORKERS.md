# Pipeline consolidation, Step 5, slice 3.3a: consuming workers on typed Core

6 December 2026. Branch `pipeline-consolidation`. First part of slice 3.3 of
Step 5 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 3.2](2026-12-05-PIPELINE-STEP-5-REUSE.md).

## Result

- The typed reuse stage ("checked reuse", `Core.Typed.Reuse`) now makes
  consuming workers. Before this, only the erased pass (`Reuse.hs`) made them.
- Two rules of slice 3.2 that left functions to the erased pass are fixed
  (see "The residue").
- Functions kept on the erased lowering because of reuse: posix 36 -> 0,
  QOS 112 -> 14. The 14 are `measure` in `scene2d.fpr`, which 14 programs
  link and which is kept on purpose (slice 3.2, "The proof").
- Posix corpus: all 151 programs byte for byte the same as with the stage
  off. QOS corpus: 1,999 lines smaller over 19 programs, none larger. Each
  changed function allocates one cell fewer.
- Benchmarks: the 17 benchmark executables are byte for byte the same as
  slice 3.2's.
- Compile cost: +0.9% allocation over the stage off (slice 3.2: +0.5%).
- `FPR_NO_TYPED_REUSE=1` still turns the whole stage off.
- **Not done in this part:** list-spine, element and owned-map reuse
  (`Reuse.ListSpine`), then Step 3b. See "What is left".

## The residue

The census after slice 3.2 named the QOS dungeon's rule functions (`hurt`,
`bag`, `endTurn`, `takeOne`, `useItem` and five more) as kept for reuse.
Two rules refused them.

1. **An update over an open row.** `hurt m n` is polymorphic in the rest of
   `m`'s row. After `say` is inlined, `{ m | hp = hp }` is a `PlannedUpdate`
   whose type is an open row, so `closedRow` found no product. A plan with
   one layout branch names the fields it writes. That branch is now the
   product (`productOf`).
2. **The scalarized rule was too wide.** Slice 3.2 skips a cheap local
   product that the erased optimizer keeps in registers
   (`Core.Opt.Pipeline.localProductsWith`). On QOS that optimizer covers
   every width, and the rule skipped every cheap root. The optimizer takes
   a local apart only when every use is a projection. An update erases
   through a `let` of its base, and a passed or returned local is a whole
   use, so neither is ever taken apart. The rule now skips a root only when
   every use of it (or of a name bound to it) is a field read or a pattern
   (`projected`). `measure` is still skipped, as intended.

## Consuming workers

```
follow m = { m | camx = ..., camz = ... }.
tick m = m1 = { m | ms = m.ms + tickMs }; take (follow m1).
```

`follow` returns, on every path, a product of `m`'s layout built from `m`.
A caller that holds a fresh `m1`, and does not use it after the call, can
give `follow` the cell to build its result over. `follow`'s own callers
pass borrowed values, so the definition itself is not changed: it gets a
private worker that owns the parameter.

- **The plan** (`Reuse.planClosed`). The first parameter of a definition
  whose body, with that parameter as the root, passes the slice 3.2 proof
  (`consume`). The shape is the body's result shape, or the one product
  shape its calls of itself pass at that slot. Same limits as the erased
  pass: at most 64 parameters, a body of at most 256 nodes, at most 128
  plans, no `$worker.` definitions, no list builders.
- **The worker** (`Reuse.workerClosed`). A copy of the body under fresh
  binders, proved again, added as a private entry `$worker.consume.N.f` of
  the definition's closed function, as product-return twins are. A call of
  the definition itself that passes a product of the shape at the slot
  calls the worker, with that product built over the cell.
- **The hand-off.** A new case of `consume`: a call of a planned definition
  whose argument at the slot is the root, and whose other arguments only
  read and reset nothing, calls the worker. The cell comes back as the
  result, so the result may be the next root. `useRoot` also accepts a call
  whose one argument that names the root hands the cell on (`take (follow
  m1)`). The other arguments must not name the root and must reset
  nothing, whatever order they are evaluated in.
- **Across the image** (`Core.Typed.Pipeline.reusePrograms`). A dry run
  finds which plans some call reaches. Only definitions that call a
  candidate are rewritten for it. Only those workers are made. Callers
  import the workers' contracts (`codeLibrary`). A call is handed to a
  worker only as an instance of the worker's contract (`checkInstance`, the
  verifier's own test), and only when the contract quantifies every
  variable of the worker's types. A worker that is not used is not kept.
- **Resets.** A worker call is a call of its definition for the reset
  analysis (`resets` reads `$worker.consume.N.f` as `f`). Without that, a
  worker call written by an inner rewrite would hide its definition's
  resets from an outer root.
- **The erased pass** no longer plans a worker whose name the program
  already defines. Before this, its count of workers included the typed
  ones that callers already reach.

## What differs

| | posix (151) | QOS (161) |
|---|---|---|
| compile failures | 0 | 0 |
| emitted assembly lines, stage off -> on | 17,589,346 -> 17,589,346 | 23,329,690 -> 23,327,691 |
| functions kept on the erased lowering for reuse | 36 -> 0 | 112 -> 14 |
| consuming workers made by the erased pass | 0 -> 0 | 2 programs -> 0 |

Both columns compare this compiler with the stage on and off. Posix: every
program's assembly has the same md5. QOS, functions that changed, with
calls of `fpr_alloc` off -> on:

- `find` and `gotoLine` in the editor (6 programs): 4 -> 3, 3 -> 2.
- `ring`, `rrect`, `strips` in `scene2d.fpr` (seen in
  `tests/appsession.fpr`): 14 -> 12, 14 -> 12, 6 -> 5.
- `main` of `tests/editbuf.fpr`: 77 -> 76.
- The dungeon programs: the rule functions above now take the typed path.
  `tick` calls `follow`'s worker, now made on typed Core.

## Measured

- Benchmarks: the 17 executables of the usual table (apps, clbg, sha,
  strbuild, helpers) are byte for byte the same as slice 3.2's. Times, peak
  memory and output are therefore the same.
- Compile cost, this compiler, stage on against off, bytes allocated
  (`+RTS -s`, fresh units): `examples/logbook.fpr` 53,274,463,976 ->
  53,762,975,144 (+0.92%), `examples/pos1.fpr` 72,480,845,864 ->
  73,133,563,472 (+0.90%). Wall time was within noise (30.1-30.2 s, 41.1-41.2
  s). Before the dry run was limited to the definitions that call a
  candidate, it was +1.25% and +1.19%.

## The gate

The stand-in for QOS `check-all`, from QOS `0121251` with this tree as
`FPRISC_ROOT`:

- `fpr sol tools/sweep.sol`: Sol build, package and run smoke passed.
- `fpr sol tools/native-fixtures.sol plic blockrange`: 2 passed.
- `fpr sol tools/native-image-check.sol rv64`: 3 passed.
- All 161 programs of the QOS corpus compile for `qa64` (0 failures).

## Verification

- `make unit-tests`: 56 suites pass. `TypedReuse` has four new checks:
  - an update over an open row with one layout is built over an updated
    local;
  - a definition that rebuilds its parameter gets a consuming worker;
  - a fresh local passed to it is handed to the worker;
  - a local read after the call keeps its cell.

  The existing check that one arm handing the root to an unknown call keeps
  the cell on every arm caught a first version of the argument case, which
  now requires the argument to actually hand the cell on.
- Sol checks (`tests/run.sol --jobs 5`): 50 run, 0 unexpected outcomes.
- Posix corpus 151 and QOS corpus 161 compile, 0 failures, compared with the
  stage off.

## What is left

- **List spines, elements and owned maps** (`Reuse.ListSpine`, 1,076
  lines) stay on the erased pass. Posix: owned-map workers
  (`$worker.mapown.*`) in `tests/std/hashmap.fpr`, `tests/std/map.fpr`,
  `tests/std/ownedmapfold.fpr` and `examples/ideal/report.fpr`. QOS: the
  dungeon programs. No spine or element workers appear in either corpus.
  The pass reads erased TRMC forms (`$trmc.setTail`, `$worker.trmc.*`).
  On typed Core, TRMC is `ListBuilder` and `SetField`, so the port is its
  own piece of work.
- Step 3b: `NormalizeForReuse` out of the native path, once nothing the
  erased reuse pass does is still needed.
