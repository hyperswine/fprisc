# Pipeline consolidation, Step 3a: emission decided without comparing

5 December 2026. Branch `pipeline-consolidation`. Step 3a of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [Step 2](2026-12-05-PIPELINE-STEP-2.md).

## Result

- Whether a function is emitted from its typed plan is no longer decided by
  building the plan's Core, normalizing the erased input a second time and
  comparing the two up to binder names. It is decided from what the erased
  optimizer did to the function. Outside the checking mode the plan's Core is
  never built.
- Emitted code is byte-identical on all 151 posix and 161 QOS programs.
- On `examples/logbook.fpr`, 2,606 of 2,607 typed functions are emitted
  directly (2,433 before). The other 173 used to be lowered both ways and
  found equal; why their plan's Core differed textually was not investigated.
- **Two parts of the gate are not met**, both for reasons the status page
  itself gives. See "The gate".

## The decision

`Core.Opt.Pipeline` now reports, per unit, the definitions each pass changed
(`optimizationReshaped`), in two sets:

- **late**: changed by constructor reuse, product returns or product packs.
  Final: the erased lowering is used.
- **early**: changed by local products or the worker pass, which run before
  normalization. These are only candidates. The worker pass moves lets in many
  definitions it gives no worker (584 on logbook), and normalization then
  gives them the form the untouched definition would have had.

`Codegen.nativeSelect` emits the typed function when the function is not
placed, not in `late`, has no vector kernel site, and either is not in `early`
or the optimizer's result is literally what the plan's two rewrites
(`rewriteErased`: let normalization, string building) make of the optimizer's
input. A function no pass touched needs no comparison of any kind.

Let normalization and string building are not counted as changes because the
typed plan makes the same two rewrites (`Codegen.LowerTyped`).

## What is given up

Before, a plan that stood for other Core than erasure produced (a planning
disagreement) stopped every compile. Now that is detected only in the checking
mode, `FPR_TYPED_LOWER_CHECK=1` (`tgtTypedCompare`), which still lowers every
function both ways and makes any difference a compiler error. That mode is
what the typed-lowering check and the `LowerTyped` unit suite run; the unit
check "a differing typed function is a disagreement" moved to it. An ordinary
compile trusts the plan of a function nothing reshaped.

## Measured

Compiler allocation (`+RTS -s`), Step 2 against this step, same output:

| Program | Step 2 | Step 3a | Change |
|---|---|---|---|
| `examples/logbook.fpr` | 51.78 GB | 51.44 GB | -0.66% |
| `examples/pos1.fpr` | 70.45 GB | 70.01 GB | -0.62% |
| `examples/wasm/calc.fpr` | 25.73 GB | 25.55 GB | -0.72% |
| `tests/base/inlining.fpr` | 2.607 GB | 2.584 GB | -0.89% |

Compile time is unchanged within noise (logbook 29.0 s, pos1 39.4 s). The
plan comparison was a small share of the compile; the saving is real but not
a speed-up anyone will notice.

## The gate

- *"No function outside the reuse path is normalized twice."* **Not met.** The
  plan-side second normalization (of the erased reference, for the comparison)
  is gone except for the `early` candidates. But `NormalizeForReuse` still runs
  `normIn` over every function of the unit, because reuse analysis reads
  normalized code and decides only afterwards which functions it changes; a
  function that then goes the typed way was normalized once on erased Core for
  nothing, and once in its plan. Removing that needs reuse to read typed Core,
  which is Step 3b inside Step 5.
- *"`compile-budget` allocation drops by the plan-comparison share."* Met:
  the table above.
- *"`Core.Opt.Normalize` is still imported, by the reuse pass only."* **Not
  met as written.** Importers now: `Reuse.Analysis` and the `NormalizeForReuse`
  pass (reuse, Step 3b); `Codegen.LowerTyped.rewriteErased` (the `early` check
  and the checking mode); `Codegen` for `--arc`'s `normalizedArc` and for
  `indexedMemory` (unfuelled targets, another function in the same module);
  `Emit`/`Support` for `normArc` (`--arc`, Step 6). `Compiler.Native.TypedLowering`
  no longer imports it.

## Checks

- Both corpora byte-identical (hashes of every output file).
- `FPR_TYPED_LOWER_CHECK=1` on logbook: passes.
- `make unit-tests`: 53 suites pass. `tests/run.sol --jobs 4`: 50 checks, 0 unexpected.
- Not run: the QOS sweep.
