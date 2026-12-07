# Pipeline consolidation, Step 4: kinds from checked interfaces

5 December 2026. Branch `pipeline-consolidation`. Step 4 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [Step 3a](2026-12-05-PIPELINE-STEP-3A.md).

## Initial result on 5 December

- `Kind(..)` lives in `Compiler.DataLayout`. Twelve modules import it from
  there; none imports it from `KernelKinds`.
- Scalar workers (`Workers.hs`) and named vector callbacks
  (`Core/Opt/Vector.hs`) take their parameter and result kinds from checked
  interfaces only. The unchecked and guarded fallbacks are removed.
- `KernelKinds` lost `componentSignatures` and `signatureStrict`. It keeps
  `verifyComponent`, which checks given kinds against erased bodies and infers
  nothing, and `signature`.
- **The gate is not met.** `signature` is still imported by
  `Core/Opt/Vector.hs` for two kinds of derived body. See "The gate".
- Emitted code is byte-identical on all 151 posix and 161 QOS programs.

## What the fallbacks did on the corpus

Measured before removing them, over both corpora, with scalar workers switched
on (`FPR_SCALAR_WORKERS=1`; they are opt-in) and a trace on each decision.

Scalar worker components:

| outcome | posix | QOS |
|---|---|---|
| checked, inference agreed | 13 | 3 |
| checked, inference declined, bodies verified | 2 | 0 |
| guarded (incomplete checked interface, inferred) | 0 | 0 |
| unchecked (no checked interface, inferred) | 0 | 0 |

Named vector callbacks (distinct functions):

| outcome | count | kinds used |
|---|---|---|
| checked and verified | 10 | checked |
| checked, body not verifiable | 4 | lenient inference returned nothing |
| incomplete checked interface | 14 | lenient inference returned nothing |

So neither fallback supplied a signature anywhere. The four unverifiable
callbacks are the four lifted lambdas of `columns` in `examples/swarm.fpr`;
the fourteen incomplete ones have a boxed or type-variable position
(`pictureCells`, `parVectorAppend`, `reduceChunk`, and so on).

## What changed

`Workers.scalarWorkers`: a component gets workers when every member's checked
interface is all raw words (`KI`/`KB`, at least one `KI`), the arities match,
and `verifyComponent` accepts every member body under those kinds. A component
with an incomplete checked interface has no worker. Checked kinds the bodies
contradict still stop the compile. `Agreement` is one counter; the assembly
note is `# signature bridge: checked=N`.

`Vector.callbackKinds`: checked and verified, or no raw-word kernel. The
compile error for "strict inference contradicts the checked kinds" is gone
with strict inference; such a callback now simply has no kernel.

Behaviour that differs from before, none of it reached by either corpus:

- a function with no checked interface (hand-built Core in tests) gets no
  scalar worker and no vector kernel, where inference used to supply kinds;
- a callback that only moves its argument and has an incomplete checked
  interface used to be planned as Int and fall back at the runtime kind guard
  when the data was not Int. It now has no kernel.

## The gate

"Zero imports of `KernelKinds` inference functions across `compiler/`."

At the initial checkpoint, one module still imported an inference function:

- `signature` in `Core.Opt.Vector.typePlan`, for **record-map fields**
  (`mvFields`) and for **SoA dual bodies** (`spSoa`).

Both are bodies the vector planner derives itself, by projecting a callback
onto columns. They have no name and so no checked interface. On the corpus
they occur in `examples/swarm.fpr` and `tests/base/vecshape.fpr`, and every
solution is all `KI`.

A checked source for them is the column kinds of the record layout, which is
the field types of the record. That is the data Step 5 moves onto typed Core
(reuse and layout decisions read typed functions). `signature` and the solver
that serves it go when the derived bodies are built from typed columns.
`verifyComponent` shares the same solver and stays: it is a checker.

## Verification

- Both corpora hashed against Step 3a: 0 of 151 and 0 of 161 programs differ.
- 53 unit suites pass; 50 Sol checks, 0 unexpected outcomes.
- Unit tests that build erased Core by hand had been relying on inference.
  They now state checked kinds through `withCheckedKinds`
  (`Core.Opt.ProductParameters`, for tests only): `tests/CorePipeline.hs`,
  `tests/WorkersCheck.hs`, `tests/TypedIR.hs`, `tests/KernelIR.hs`.
- Unit coverage lost: four `WorkersCheck` cases asserted that a field worker
  of a hand-built tuple loop also got a scalar worker. That needs the fields'
  checked types, which hand-built Core lacks; the cases now assert the field
  worker and that nothing is inferred for it. No other test asserts that
  chain by name; a test built from typed layouts is owed.
- Not run: the QOS sweep (not run for Steps 1 to 3a either), and the corpus
  hash with `FPR_SCALAR_WORKERS=1` (no baseline was kept for that mode; the
  trace counts above show no component took a removed path).

## Retirement in compiler revision 298

The vector planner now takes capture, accumulator and projected field kinds
from checked types. An in-place map takes its result kind from the destination
column. For an open record, a shape guard selects the matching layout.
Without a guard, the planner can use a column only if the compatible layouts
agree on its kind at that offset. Those layouts participate in unit cache
identity. Missing or ambiguous evidence declines the specialization.

The compiler has removed `KernelKinds.signature` and its default-to-integer
behavior. The verifier checks the projected expression against the supplied
signature. A typed regression swaps two floating-point fields using only
copies. An RV64 execution check preserved signed zero, a NaN payload and
subnormal bits on the kernel path. The preceding compiler took the fallback.

Against e19252b8, seven fixtures across five targets gave 30 identical
assembly builds and five matching refusals. All 19 imports in a cold
AArch64 swarm build matched. The root differed only in 102 embedded revision
strings. Allocation in one cold compile per version was 11,276,174,680 bytes
before and 11,276,345,536 after. The 32 host conformance cases passed.
Each of RV32 and RV64 passed 700 scalar cases, 1,500 record cases and the
division-by-zero check in QEMU. The RV64 ARC ownership check and the
static-arena execution passed. A fresh macOS ARM64 QOS Portable host ran
the revision 298 hello application and returned 55 for the fold and clamp.
All 61 Cabal suites and the hello, std-live and pos1 compile budgets passed.
