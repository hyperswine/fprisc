# Compiler Pipeline Consolidation: Current Status & Next Steps

**Date:** 2026-12-04  
**References:**
- `docs/2026-11-07-PIPELINE-REFACTORING-ROADMAP.md` (P0–P7 roadmap)
- `docs/2026-12-01-CLEANUP-ROADMAP.md` (monolith splits & repo hygiene)
- `docs/2026-12-01-TYPED-LOWERING-AUTHORITATIVE.md` & `docs/2026-12-01-TYPED-PLAN-NORMALIZATION.md` (P2 milestones)

---

## Integration update

The inventory below describes the original baseline. The integrated native
compiler emits ordinary functions from the typed plan. The erased optimizer
is now a test oracle. Revision 299 removed the separate checked-expression
emitter. ARC's instrumented Core and checked plans now enter the same
expression-to-SSA implementation. ARC still constructs its ownership plan
in named Core. Native preparation binds it once. Vector selection reads the
scoped callback bodies used for SSA emission, including imported bodies.
See [shared native expression emission](2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md#shared-native-expression-emission), the
[Step 6 emission gate](2026-12-07-PIPELINE-STEP-6-NO-ERASED-OPTIMIZER.md)
and [Step 7 shared summaries](2026-12-07-PIPELINE-STEP-7-SHARED-SUMMARIES.md)
for the remaining work. Recursive local initializers and eager rebinding
are covered by [the desugaring census](2026-12-06-NATIVE-DESUGARING-CENSUS.md).

The [7 December checkpoint](2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md#region-control-and-the-eight-hour-checkpoint)
records the shared region control path, focused target checks and the
remaining ARC and Sol boundaries.

## 1. Current Status

The compiler is **halfway to a single clean pipeline**. Structural monoliths have been split and P2 typed lowering is now authoritative for the majority of functions, but the compiler still executes a **dual typed + erased architecture** with duplicate passes and legacy compatibility seams still wired in.

In roadmap terms:
- **P0 (semantic inventory & baselines):** Complete.
- **P2 (typed lowering):** ~90% complete for non-ARC functions untouched by erased-side passes.
- **P3 (single representation/worker/product planner) & P4 (single typed optimizer):** Not yet consolidated; these are what keep the erased pipeline and `Codegen.Lower` alive.
- **P1 / P5 / P6 (shared analysis manager, SSA effect optimization, unified obligation placement):** Still incremental.

---

## 2. What Has Already Been Cleaned Up

- **Authoritative typed lowering for most functions.** `Codegen.LowerTyped` with `normalizePlan` now emits most typed-class functions directly without lowering erased Core a second time (measured on `examples/logbook.fpr`: **2,315 of 2,480** typed functions emitted directly, up from 1,446).
- **Monolith refactoring completed.** `Infer.hs`, `Reuse.hs`, `Codegen/Target/{A64,X64}.hs` (factored via `Codegen.Target.Select`), `Sol/VM.hs`, `Sol/Main.hs`, `runtime/runtime.c`, `runtime/actors.c`, and `hal/unix/gfx.c` have all been split into focused modules.
- **Typed Core owns most front-end/high-level passes.** `Core.Typed.Pipeline` already handles monomorphization (`Monomorphize`), callback specialization (`Callback`/`Specialize`), typed inlining (`Inline`), list/vector fusion (`ListFusion`/`Fusion`), TRMC (`Trmc`), `case`-known (`CaseKnown`), and typed normalization (`Normalize`).
- **`KernelKinds` is already acting as an agreement checker.** In `Workers.hs` and `Core/Opt/Vector.hs`, checked interfaces already drive signatures where available, with `KernelKinds` verifying agreement rather than acting as sole authority.

---

## 3. Remaining Duplicate Work & Legacy Paths

### 3.1 Two Parallel Optimizer Pipelines
Every native compile still runs:
1. `Core.Typed.Pipeline` (typed specialization, inlining, fusion, TRMC, normalization),
2. `Core.Typed.Erase` (erasure to untyped Core), and
3. `Core.Opt.Pipeline` (`LocalProducts`, `FuseVectors`, `MakeWorkers`, `NormalizeForReuse`, `ReuseConstructors`, `BuildStrings`, `PairReturns`, `LocalPacks`).

Because `Core.Opt.Normalize.normIn` runs *after* erasure on match-planned code, `Codegen.LowerTyped.normalizePlan` had to replicate `normIn`'s let-rewrites rule-for-rule so the typed plan would match what the erased optimizer hands to lowering.

### 3.2 Two Native Lowering Engines (`Codegen.Lower` vs. `Codegen.LowerTyped`)
Both `Codegen/Lower.hs` (58 KB) and `Codegen/LowerTyped.hs` (44 KB) remain live:
- Any function reshaped by erased-side passes (erased inlining, `$strcat3`/`$strcat4`/`$strcatT` chains, worker wrappers, constructor reuse, region placement) or targeting the ARC profile still falls back to `Codegen.Lower` or the dual-lowering comparison path.
- On `examples/logbook.fpr`, 165 typed functions still run the comparison path, 112 stay on erased lowering due to optimizer reshapes, and 85 stay on erased lowering as worker wrappers.
- Even for direct-emitted functions, the compiler still constructs the plan Core and diffs it against the erased Core to prove eligibility before skipping `Codegen.Lower`.

### 3.3 Legacy Desugaring & Compatibility Fallback
- `Compiler/Native/Core.hs` still imports `Frontend.Desugar as Legacy`, maintains a `compatibility` fallback map (`Legacy.compileGroup` + `Legacy.liftFix`), and exports the migration facade (`Desugared`, `desugarCheckedUnit`, `lowerToUntyped`).
- `Frontend.Desugar` is still imported by `Compile.hs`, `Compiler/Compile/Support.hs`, `Compiler/Native/Core.hs`, and `FPRISC.hs` (and still houses layout helpers like `tidFor` and `collectI64Fields`).
- `Inline.hs` (`inlineCompatibilityWithImports`, `inlineSmall`, `vecPeekCompatibility`) and `Mono.hs` (`qualifyAux`, `specializeCompatibilityWithProducts`) remain imported by `Compiler/Compile/Emit.hs` and `Compiler/Compile/Support.hs`.

### 3.4 Erased-Side Representation & Worker Passes
`Workers.hs`, `KernelKinds.hs`, `Representation.hs`, `Core/Opt/PairReturns.hs`, `Core/Opt/ProductParameters.hs`, `Core/Opt/StoredLists.hs`, `Core/Opt/Vector.hs`, `Core/Opt/Fusion.hs`, and `Core/Opt/Normalize.hs` all remain active in the native compile path.

---

## 4. Ordered Steps to Consolidate the Pipeline

Steps are ordered from lowest-risk / highest-clarity deletions to the deeper P3/P4 migrations, each with a concrete retirement gate.

**This order amends the 7 November roadmap, deliberately.** The roadmap's dependency order is P0 -> P2 -> P3 -> P4, and its list of first reviewable changes puts the P3 scalar representation plan ahead of P4's typed-only optimization. Here two P4 slices (Steps 2 and 3a) come before P3 (Step 5). The reason is measured: on `examples/logbook.fpr` the functions still kept on the erased lowering by the optimizer are held there by `strcat` chain joining and 66 erased-only inlined applications, both P4 work with no ABI effect, while every P3 slice changes an ABI and needs the QOS pairing gate. Doing the ABI-neutral slices first shrinks what P3 has to compare. The roadmap's other rules stand: each change names the production path it removes, and no promotion combines several semantic or ABI changes.

### Step 1: Retire the `Frontend.Desugar` compatibility seam, `Inline.hs`, and `Mono.hs`
- **Work:**
  - **First, count.** The compatibility map is filled by live code, not only by stale callers: `Frontend/Desugar/Typed.hs` adds an entry when a definition's clauses differ from the checked owner, and for "compatibility-only structure expansion". Report how many entries each reason produces over the P0 corpus, the std library and a QOS build. That count decides whether the rest of this step is a deletion or a port of those two cases into `Frontend.Desugar.Typed`.
  - Move pure layout helpers (`tidFor`, `collectI64Fields`) out of `Frontend.Desugar` into `Compiler.DataLayout`. `tidFor` is also used by `Codegen/Lower.hs`, which lives until Step 6, so the helper moves and that import follows it.
  - Port whatever the count finds, then remove `Legacy.compileGroup` / `Legacy.liftFix` and the old `Desugared` facade from `Compiler.Native.Core`.
  - Remove `inlineCompatibilityWithImports` / `specializeCompatibilityWithProducts` calls in `Compiler/Compile/Emit.hs` and `Compiler/Compile/Support.hs`, then delete `Inline.hs`.
  - `Mono.hs` stays: Sol specializes with `Mono.specializeFunctions` (`sol-vm/Sol/Main.hs`). Remove its native entry points (`qualifyAux`, `specializeCompatibilityWithProducts`) once nothing native imports them; the module is deleted only if Sol's specialization moves too, which is not part of this plan.
- **Gate:** Full compiler + QOS test suite green with zero `selectionCompatibility` entries; no native module imports `Inline` or `Mono`.

### Step 2: Port the last erased-only rewrites into `Core.Typed` (P4, Slice 1)
- **Work:**
  - Move `BuildStrings` (`$strcat3` / `$strcat4` / `$strcatT` chain combining and adjacent literal folding) from `Core.Opt.Pipeline` into `Core.Typed`.
  - Cover the remaining ~66 erased-only inlined applications and `Core.Opt.Fusion` compatibility cases in `Core.Typed.Inline` / `Core.Typed.Fusion` so `FuseVectors` no longer needs to run on erased Core.
- **Gate:** On `examples/logbook.fpr` (and the P0 corpus), the "reshaped by optimizer" and "compared" counts drop to zero for non-worker, non-reuse functions; `FPR_TYPED_LOWER_CHECK=1` passes byte-for-byte.

### Step 3: Eliminate duplicate normalization (`Core.Opt.Normalize` vs. `LowerTyped.normalizePlan`) (P4, Slice 2)

`normIn` has two kinds of consumer, so this step has two parts and only the first can land here. Constructor reuse needs normalized code: `NormalizeForReuse` in `Core/Opt/Pipeline.hs` and `normIn` in `Reuse/Analysis.hs`. Reuse stays on erased Core until Step 5.

- **3a, here. Work:** For functions that do not take the reuse path, keep let-normalization in one place (either post-match-plan in `LowerTyped` or on typed Core): stop building plan Core only to diff it against `normIn`'s output, and stop running `normIn` on them as a second pass.
- **3a Gate:** No function outside the reuse path is normalized twice; `compile-budget` allocation drops by the plan-comparison share for those functions. `Core.Opt.Normalize` is still imported, by the reuse pass only.
- **3b, as the last part of Step 5's reuse slice. Work:** With reuse analysis reading typed Core (or the ownership plan), remove `NormalizeForReuse` and the `normIn` call in `Reuse/Analysis.hs`.
- **3b Gate:** `Core.Opt.Normalize` removed from native compile paths.

### Step 4: Extract `Kind` and retire `KernelKinds` inference (P2/P3 Bridge)
- **Work:**
  - Move the `Kind(..)` data type out of `KernelKinds.hs` into a shared representation module (`Compiler.Native.Representation` or `Compiler.DataLayout`).
  - Remove unchecked fallback paths in `Workers.hs` and `Core/Opt/Vector.hs` so checked interfaces are the sole source of parameter/return kinds.
  - Delete `KernelKinds.hs` inference once no unchecked native path remains.
- **Gate:** Zero imports of `KernelKinds` inference functions across `compiler/`.

### Step 5: Move representation, worker, product-return, reuse, and region passes onto Typed Core (P3)
- **Work:**
  - Consolidate `Workers.hs`, `Representation.hs`, `Core/Opt/PairReturns.hs`, `Core/Opt/ProductParameters.hs`, `Core/Opt/StoredLists.hs`, `LocalProducts` / `LocalPacks`, `Reuse`, and region placement so they operate on typed Core (or a single explicit representation/ownership plan consumed directly by `LowerTyped`).
  - Migrate in vertical slices (scalar workers -> product returns/packs -> reuse & regions), keeping each slice reviewable. The reuse slice ends with Step 3b: the last consumer of `Core.Opt.Normalize` goes with it.
- **Gate:** Every ABI-touching P3 slice passes the QOS pairing gate (green QOS `check-all` at a recorded `fprisc`/`qos` commit pair) and P0 corpus drift review.

### Step 6: Support ARC in `Codegen.LowerTyped` and delete `Codegen.Lower` (P2/P4 Exit)
- **Work:**
  - Wire ARC lowering obligations into `Codegen.LowerTyped` so ARC no longer falls back to `Codegen.Lower`.
  - Remove the plan-vs-erased eligibility diffing and `tgtTypedCompare` dual-lowering scaffolding from `Codegen.nativeSelect` and `Compiler.Native.TypedLowering`.
  - Delete `Codegen/Lower.hs` and `Core/Opt/Pipeline.hs` from the native pipeline.
  - Retain `Core.Typed.Erase` only if Sol bytecode or another non-native consumer still requires erased Core; otherwise retire it too.
- **Gate:** Single authoritative path `Typed Core -> Representation/Ownership Plan -> LowerTyped -> SSA`; `compile-budget` recovers the plan-comparison overhead; all native profiles (Base, QOS, builtin, ARC, RV32) green.

### Step 7: Unify SSA-level analyses and runtime-obligation placement (P1 / P5 / P6)
- **Work:**
  - With a single typed-to-SSA pipeline in place, build shared checked summaries/invalidation (P1) alongside their consumers in `Codegen.Simplify`, `Codegen.Interval`, `Codegen.LoopOptimize` (P5), and `Codegen.Placement` (P6) so range, effect, stack, allocation, and scheduling checks share one analysis layer instead of re-discovering facts per pass.
- **Gate:** P0 corpus + resource/WCET admission checks pass with unified summaries and explicit invalidation on edits.
