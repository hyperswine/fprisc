# Pipeline consolidation, Step 5, slice 3.2: constructor reuse on typed Core

5 December 2026. Branch `pipeline-consolidation`. Second part of the third
slice (reuse and regions) of Step 5 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 3.1](2026-12-05-PIPELINE-STEP-5-REGIONS.md).

## Result

- Constructor reuse is made on checked code, as the last link stage
  ("checked reuse", `Core.Typed.Reuse`), after region placement and product
  returns. Typed Core has a node for it: `ReuseCell root product`.
- The erased pass (`Reuse.hs`) still runs after erasure and keeps what the
  typed stage does not do yet: consuming workers, list spines, elements and
  owned maps. On a function the typed stage has rewritten it finds nothing
  more to do, so the two do not compete.
- Posix corpus: the same output (every program the same number of lines;
  four checked byte for byte). Functions kept on the erased lowering because
  of reuse: 36 -> 8.
- QOS corpus: 910 lines smaller over 14 programs; the rest the same.
  Functions kept for reuse: 112 -> 52.
- Benchmarks: same times, peak memory and output.
- Compile cost: +0.5% allocation.
- `FPR_NO_TYPED_REUSE=1` turns the stage off (the erased pass then does all
  of it, as before).

## The node

`ReuseCell root e`: `e` is a product written in place (a constructor, tuple
or record value, or an update of the local `root` itself), built over the
cell `root` holds. The verifier checks the form and that `root` is in scope;
`Core.Typed.Reuse` proves the rest. Erasure and the typed plan both write
the marker the erased lowering already reads (`$reuse.fresh root (CMk ..)`,
lowered to `OReuse`): the fields first, then the stores. An update of the
root becomes one arm per layout, each built over the root.

## The proof

The erased pass's rules (`Reuse.hs`, `Reuse.Analysis`), on checked code:

1. **The root.** A `let` whose value is, on every path, one product shape
   written in place (or a failure). A product taken apart where it is built
   (`(q, r) = (a, b)`, `case (a, b) of ...`) has no name; it is given one
   when a product is then built over its cell, and only then.
2. **Only reads until the store.** Between the binding and the store the
   root is only read: a field, a pattern that takes it apart, an update of
   it. A local bound to the root is the root under another name. It is never
   passed, captured, stored in another value or returned inside one.
3. **No pool reset in between.** Nothing evaluated may reset the pool the
   cell is in: a call region, a call of a function that reaches a reset, or
   a call through a value. The functions that reach a reset are
   `Reuse.Analysis.poolResetters` over the erased projection of the whole
   image, plus the functions of the planned loops (their regions are put in
   at emission, so their bodies do not show them yet) and any name two
   artifacts define differently.
4. **Handing on.** A path that gives the root's cell (the reused product, or
   the root itself) to a `let` makes that local the next root.

The twins of product returns (`$worker.retN.*`) build nothing at their
results and are left alone, as are list builders, whose cells follow their
own protocol.

One rule is the erased pipeline's order rather than the proof: the erased
optimizer keeps a cheap local product that is only taken apart in registers
(`Core.Opt.Pipeline.localProductsWith`) before its reuse pass runs, so such
a local never needs a cell. The typed stage does not make one a root at the
widths that optimizer covers (all widths where pair returns are off, widths
below 2 and above 8 where they are on). Without this rule `measure` in QOS
`programs/mods/scene2d.fpr` allocated one cell more than before. The rule
errs on the side of leaving a local alone; the erased pass then decides as
it did.

## What differs

| | posix (151) | QOS (161) |
|---|---|---|
| compile failures | 0 | 0 |
| emitted assembly lines | 17,589,346 -> 17,589,346 | 23,329,690 -> 23,328,780 |
| functions kept on the erased lowering for reuse | 36 -> 8 | 112 -> 52 |
| functions emitted directly from the typed plan | 91,790 -> 91,821 | 135,463 -> 135,525 |
| functions in the `worker` emission class | 1,148 -> 1,145 | 13 -> 11 |

Posix: every program has the same line count with the stage on and off;
`examples/wasm/calc.fpr`, `examples/printer-telemetry.fpr`,
`tests/std/http.fpr` and `examples/logbook.fpr` (where the typed stage does
the most) were compared byte for byte, same compiler, stage on and off, and
are identical.

The QOS difference is three functions of `scene2d.fpr`, which 14 programs
link: `ring`, `rrect` and `strips` (65 lines). In `strips`, after `addEnt` is
inlined, `c1` is a fresh `C2` only read by the next `addEnt`; `c2` is now
built over it (6 allocations -> 5). The erased pass did not find it.

The functions still kept for reuse are those that need a consuming worker
(`ownedTakeNotices` in `std/mqtt.fpr`, `advance` and `connected` in
`examples/printer-telemetry.fpr`, the `wasm` interpreter's steps) or a
spine, element or owned-map rewrite: slice 3.3.

## Measured

Benchmarks, best of five, slice 3.1 against this slice (M4, same session):

| Program | slice 3.1 | this slice | ratio | peak MiB |
|---|---|---|---|---|
| apps/format | 0.168 s | 0.168 s | 1.001 | 394.5 = 394.5 |
| apps/records | 0.216 s | 0.215 s | 0.999 | 127.1 = 127.1 |
| apps/sim | 0.174 s | 0.175 s | 1.003 | 4.6 = 4.6 |
| apps/treemap | 0.332 s | 0.328 s | 0.988 | 45.9 = 45.9 |
| apps/treemap_mutmap | 0.144 s | 0.145 s | 1.003 | 118.0 = 118.0 |
| clbg/binarytrees 18 | 0.372 s | 0.373 s | 1.004 | 88.6 / 88.7 |
| clbg/fannkuchredux 10 | 0.363 s | 0.357 s | 0.983 | 5.1 = 5.1 |
| clbg/nbody 5000000 | 0.489 s | 0.504 s | 1.032 | 3.2 = 3.2 |
| clbg/spectralnorm 2000 | 0.608 s | 0.607 s | 0.999 | 3.2 = 3.2 |
| clbg/mandelbrot 4000 | 1.103 s | 1.103 s | 1.001 | 7.4 = 7.4 |
| clbg/fasta 2500000 | 0.451 s | 0.453 s | 1.005 | 5.6 = 5.6 |
| sha | 0.045 s | 0.045 s | 0.995 | 39.2 / 39.1 |
| strbuild | 0.038 s | 0.039 s | 1.013 | 122.2 = 122.2 |
| helpers | 0.072 s | 0.072 s | 1.001 | 3.0 = 3.0 |

Outputs are identical on every row; the differences are noise. (`tests/bench/workers.fpr` does not link, as at
slice 3.1: it names `Bench.*` without the module.)

Compile cost, this compiler with the stage on against off, bytes allocated
(`+RTS -s`, fresh unit caches): `examples/logbook.fpr` 53,276,101,496 ->
53,557,910,792 (+0.53%), `examples/pos1.fpr` 72,485,858,920 ->
72,846,769,760 (+0.50%). Wall time was within noise (29.9-30.0 s and
40.6-41.3 s either way). The cost is the image-wide reset analysis and the
re-verification of the rewritten definitions.

## The gate

The stand-in for QOS `check-all`, from QOS `0121251` with this tree as
`FPRISC_ROOT`:

- `fpr sol tools/sweep.sol`: Sol build, package and run smoke passed.
- `fpr sol tools/native-fixtures.sol plic blockrange`: 2 passed.
- `fpr sol tools/native-image-check.sol rv64`: 3 passed.
- All 161 programs of the QOS corpus compile for `qa64` (0 failures).

## Verification

- `make unit-tests`: 56 suites pass. `TypedReuse` is new: a product from a
  fresh local's fields is built over it; a local passed to a call, a call
  that may reset the pool, a call region, another shape, or a parameter
  keeps its cell; a chain, an alias, an arm that returns the root, a cell
  handed to the next local; one arm that hands the root on keeps the cell on
  every arm; a product taken apart where it is built is named only when
  something is built over it; a cheap local the optimizer scalarizes is not
  a root.
- Sol checks (`tests/run.sol --jobs 5`): 50 run, 0 unexpected outcomes.
- Posix corpus 151 and QOS corpus 161 compile, 0 failures, compared with the
  stage off.
- `FPR_TYPED_LOWER_KEPT=1` (new) prints, per unit, the functions kept on the
  erased lowering and why (`worker`, `reuse`, `optimized`, `placed`).

## What is left

- Consuming workers, list spines, elements and owned maps (3.3), then
  `NormalizeForReuse` out of the native path (Step 3b).
- The reset analysis reads the erased projection of the image, as the
  region planner does.
