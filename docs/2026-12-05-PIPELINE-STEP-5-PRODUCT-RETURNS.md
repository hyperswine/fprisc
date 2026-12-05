# Pipeline consolidation, Step 5, slice 2: product returns on typed Core

5 December 2026. Branch `pipeline-consolidation`. Second slice of Step 5 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 1](2026-12-05-PIPELINE-STEP-5-FIELD-WORKERS.md).

## Result

- Product-return twins of functions that are not loops are made on typed
  Core, by `Core.Typed.ProductReturns`, as a checked link stage after field
  workers. The stage sees the whole image: a call in one artifact reaches the
  twin of a function in another, which the erased pass never did.
- **The erased pass is not removed.** It still makes the twins of loops,
  variant returns, nested returns, local packs and stored lists, and it
  redirects the call sites the typed stage does not recognise. See "What is
  left on erased Core".
- Over the posix corpus the register twins of plain products go from 233 to
  255 distinct functions; functions in the `worker` emission class go from
  1,202 to 1,146. Emitted code is 0.07% smaller. QOS output is unchanged: the
  QOS profile has no product returns.
- Run time and memory are unchanged on the benchmark programs (0.96 to 1.00
  on the ones that run long enough to time).
- `FPR_NO_TYPED_RETURNS=1` switches the typed stage off.

## What a product return is

    divmod a b = (a / b, a % b)
    (q, r) = divmod x y

builds a tuple only for the caller to take it apart. `divmod` gets a private
twin `$worker.ret2.divmod`: the same body, answering its two fields in
registers and building nothing. The pattern binding calls the twin. `divmod`
itself is unchanged and serves every other use.

The twin's name is its contract with lowering, as it was for the erased pass
(`Core.Opt.PairReturns.productWorkerWidth`): a function named
`$worker.retN.NAME` answers N words. In typed Core the twin has the function's
own type and is verified as any closed code.

## The rules

A function is admitted when every result is the same product shape (a tuple,
a record, one constructor with its fields) of two to eight fields, each
result being one of:

- the product written in place;
- a call of another admitted function, in result position;
- a failure.

A function that reaches itself through its calls in result position is a loop
and is not admitted here, nor is a function that forwards to one. See
"Loops".

A call site is a pattern binding whose pattern is the product's shape and
whose value is a saturated call of an admitted function. The call may come
after statements and bindings of the bound expression (an inlined wrapper
leaves its entry tick there); they are moved in front of the binding. The
call must be one consistent instance of the function's type, as for field
workers.

Twins are made only for functions a site reaches, and for the functions those
twins forward to. A twin's own calls in result position go to the callees'
twins. Twins of one definition are made first, each checked with its
definition; then every twin's result calls and every site are pointed at the
image's twins.

## Regions

Region placement runs after the link stages, on the program this stage
leaves. A region exit hands one value out, so a product in registers cannot
cross it. Three cases follow.

**Loops.** A tail-recursive function may get a loop region. Its twin would
then be the loop a second time, ending in the same region exit and the same
tuple. On `tests/bench/apps/treemap_mutmap.fpr` that was two duplicated
loops and nothing saved. So loops are left to the erased pass, which runs
after placement and gives a twin to the loops that got no region, as before.

**A twin call under a call region.** Placement may wrap a redirected call.
The call then goes to the function itself (`Core.Typed.Syntax.regionCall`,
used by lowering and by erasure): same parameters, the product as one value,
which the pattern binding takes apart as it always did. The erased pass did
the same by not redirecting such calls. The region rewrite check
(`ReceiveTurns.verifyRewrite`) accepts the function's name where the twin's
was.

**A twin whose result comes through a region exit.** A twin that is not a
loop can still end in a call that placement wraps. Lowering reads the fields
from the value the exit hands out (`Codegen.Lower.unpackProduct`). The same
path serves a twin that ends in a call of a function without a register
entry.

## Lowering

- A pattern binding of a twin call binds the fields from the registers
  (`Codegen.LowerTyped.lowerBind`); the pattern's constructor test on such a
  binding is known true.
- A twin of another unit answers in registers as it does at home
  (`Codegen.Lower.calleeOf`, imported callees). Before this the erased pass
  made twins inside one unit only, and an imported twin was called as an
  ordinary function.

## Working with the erased pass

`Core.Opt.PairReturns` runs later in the erased optimizer and now:

- does not make a twin of a twin;
- treats a register twin that is already there as the function's twin: the
  sites it recognises and the typed stage does not (a `case` on the call, a
  binding read only by field) call it. Without this a typed twin blocked
  those sites; `std/map`'s `buildAsc` lost its recursive register calls and
  `treemap_mutmap` peaked 12 MiB higher.

The owned-map analysis (`Reuse.ListSpine`) recognises a walker by name
(`insGo`). A call of the walker's twin is treated as a call of the walker, so
`Map.insert` loops on an owned map still rebuild in place.

## What is left on erased Core

| Erased-made worker kind (posix corpus, distinct) | Count | Why it stays |
|---|---|---|
| variant returns (`$worker.retN.$variant.*`) | 226 | a discriminant with scalar fields in registers: no typed form yet |
| plain twins of loops and of post-inlining shapes | part of 255 | made after region placement and erased inlining |
| owned-map workers (`$worker.mapown.*`) | 40 | reuse: slice 3 |
| nested returns, local packs, stored lists | few | depend on the erased product pass |

The typed stage's sites are pattern bindings only. A `case` on the call and a
binding read by field are redirected by the erased pass. Moving them is
mechanical once the erased pass's remaining producers move.

## Measured

Posix corpus, 151 programs, slice 1 against this slice:

| | slice 1 | this slice |
|---|---|---|
| register twins of plain products, distinct | 233 | 255 (232 common) |
| variant-return twins, distinct | 226 | 226 |
| field workers, distinct | 125 | 125 |
| owned-map workers, distinct | 40 | 40 |
| functions in the `worker` emission class | 1,202 | 1,146 |
| functions emitted directly from the typed plan | 91,564 | 91,798 |
| emitted assembly lines | 17,605,273 | 17,592,299 (0.9993) |

The 23 new twins are mostly functions called from another unit
(`MutMap.get`, `renderStyled`, `step`, `find`).

QOS corpus, 161 programs: 23,329,690 lines before and after.

Benchmarks, best of five, slice 1 against this slice (M4, same session):

| Program | slice 1 | this slice | ratio | peak MiB |
|---|---|---|---|---|
| apps/format | 0.167 s | 0.163 s | 0.977 | 394.5 = 394.5 |
| apps/records | 0.210 s | 0.210 s | 0.999 | 127.1 = 127.1 |
| apps/sim | 0.174 s | 0.174 s | 1.000 | 4.6 = 4.6 |
| apps/treemap | 0.296 s | 0.296 s | 0.999 | 45.9 = 45.9 |
| apps/treemap_mutmap | 0.139 s | 0.138 s | 0.999 | 118.0 = 118.0 |
| clbg/binarytrees 18 | 0.371 s | 0.370 s | 0.996 | 88.6 = 88.6 |
| clbg/fannkuchredux 10 | 0.365 s | 0.362 s | 0.992 | 5.1 = 5.1 |
| clbg/nbody 5000000 | 0.501 s | 0.502 s | 1.002 | 3.2 = 3.2 |
| clbg/spectralnorm 2000 | 0.607 s | 0.607 s | 0.999 | 3.2 = 3.2 |
| clbg/mandelbrot 4000 | 1.111 s | 1.109 s | 0.999 | 7.4 = 7.4 |
| clbg/fasta 2500000 | 0.454 s | 0.455 s | 1.000 | 5.7, 5.6 |
| sha | 0.045 s | 0.045 s | 0.999 | 39.2 = 39.2 |
| strbuild | 0.038 s | 0.037 s | 0.959 | 122.2 = 122.2 |
| helpers | 0.072 s | 0.072 s | 1.001 | 3.0 = 3.0 |

Outputs are identical on every row.

## The gate

As in slice 1, the QOS `check-all` no longer exists; the stand-in was run
from QOS `0121251` with this tree as `FPRISC_ROOT`:

- `fpr sol tools/sweep.sol`: Sol build, package and run smoke passed.
- `fpr sol tools/native-fixtures.sol plic blockrange`: 2 passed.
- `fpr sol tools/native-image-check.sol rv64`: 3 passed.
- All 161 programs of the QOS corpus compile for `qa64` (0 failures), with
  the same emitted line count as before the slice.

The slice does not touch the QOS ABI: product returns are a hosted Base
feature. Corpus drift is the table above.

## Verification

- `make unit-tests`: all suites pass, among them the new
  `TypedProductReturns`; `CorePipeline` gains the existing-twin case.
- Sol checks (`tests/run.sol --jobs 6`): 50 run, 0 unexpected outcomes;
  conformance 29 cases, 0 failed; std golden 64 cases, 0 failed.
- Posix corpus: 151 programs compile, 0 failures. QOS corpus: 161, 0.

Found by these on the way: a twin's result call to a twin of another
definition did not verify (30 corpus programs); an imported twin was called
as an ordinary function (`tests/std/ui.fpr` failed at run time); the first
version of the region-exit path evaluated the call twice (`mutmap` and
`vecinline` golden cases).

## Not done

- Variant returns, nested returns, local packs and stored lists on typed
  Core, and with them the removal of `Core.Opt.PairReturns`.
- `case` sites and field-read sites in the typed stage.
- Twins of loops on typed Core: needs region placement to know about
  products, or to run before this stage.
- A twin made for a call site that placement then wraps is emitted and not
  called.
- Reuse and regions: slice 3.
