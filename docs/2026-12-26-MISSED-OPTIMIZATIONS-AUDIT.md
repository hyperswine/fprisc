# Missed Optimizations & Fragile Pass Guards Audit

**Date:** 2026-12-26

**Scope:** Initial source audit of typed Core optimization passes (`compiler/Core/Typed/`) and codegen SSA passes (`compiler/Codegen/`) following the G2 `FieldWorkers.hs` fix, focused on places where an optimization silently declines on ordinary code shapes.

## Evidence and target boundaries

This inventory describes the guards before remediation. Impact ratings are hypotheses. A declined rewrite can be recovered by a later pass. With the local compiler at faf57c9b plus the RV32 field-worker changes, RV32 and AArch64 macOS assembly both showed allocations for the conditional band tuple, nested projection and Option F64 probes, and indirect application for a top-level function dictionary. Both compiled a local mixed step/limit record to direct arithmetic. These small probes do not measure workload frequency.

At audit time Compile/Emit.hs passed zero register-return capacity on RV32 and disabled typed reuse there. Local product elimination, local packs and return twins have separate gates. Enabling ordinary field parameters does not provide a multiple-result ABI. Evaluate target eligibility before changing a pass, and keep boxed fallback paths for unsupported layouts.

## Original findings by pass

| # | Pass / File | Guard / Symbol | Candidate missed by this guard | Impact |
|---|---|---|---|---|
| 1 | `Core/Typed/VariantReturns.hs` | `variantsOf` (`scalar`), `entries`, `site` | `Option`/`Result` carrying `F64`, `F32`, `I64`, `I32`, `Addr`, or boxed 1-word values; captured `$typed.mono.*` / `JoinCode` entries; `Let`-prefixed call sites | High |
| 2 | `Core/Typed/Reuse.hs` → `LocalProducts.hs` | `cheapBranches` (`cheap`) | Branchy tuples/records containing floats, strings, bitwise ops (`band`/`bor`/`bxor`), unary ops, or `Sequence` | High |
| 3 | `Core/Typed/Callback.hs` | `plain`, `knownExpr` (`RecordValue`) | Closures capturing `I64`, `I32`, `Addr`, or non-linear ADTs/`List`; mixed function+data records | High |
| 4 | `Core/Typed/Inline.hs` | `planInliningSelected` (`NullaryCallee`) | Top-level 0-arg `F64`/`F32`/`String`/`Bool` constants, nullary constructors, and record-of-functions dictionaries | High |
| 5 | `Core/Typed/Fusion.hs` | `combine` | `Vector.Lin` `fold ∘ map`, `fold ∘ filter`, `filter ∘ map`, and `map ∘ filter` | High |
| 6 | `Core/Typed/ProductReturns.hs` & `LocalProducts.hs` | `made`, `site`, `written` | Helpers returning `PlannedUpdate` (`{ s | x = ... }`); direct record projections; saturated `Apply (Global ctor) args` in `LocalProducts` | Medium |
| 7 | `Core/Typed/CaseKnown.hs` & `FieldWorkers.hs` | `RecordField`, `leaf`, `exposeCell`, `built`, `atom` | Multi-segment projections (`r.a.b`); non-tail `Match` scrutinees; out-of-order `RecordValue` with non-quiet fields; float literals in `atom` | Medium |
| 8 | `Codegen/RawInts.hs` | `settleRawSet` (`splittable`), `ofIntCall` | Branch-specific native float work in checked integer loops; `F32.ofInt` | Codegen |
| 9 | `Codegen/Simplify.hs` | `fuseFloatTrees`, `hoistVariantDispatch` | Interleaved non-`Pure` ops (loads, safepoints, exact-int ops) breaking float tree fusion; `else` blocks with extra instructions breaking `OVariantOf` chains | Codegen |

---

## High Impact

### 1. `Core/Typed/VariantReturns.hs` — Sum Return Unboxing Gaps

- **`variantsOf` (`scalar`)**: Only admits `TC n` for `n ∈ ["Int", "Bool", "Unit", "String"]` and `TV _`. It rejects `F64`, `F32`, `I64`, `I32`, `Addr`, and 1-word boxed values (`List`, records, tuples, ADTs). Unless another pass removes the allocation, a helper returning `Option F64`, `Result F64 String`, or `Option {x: Int, y: Int}` stays heap-allocated.
- **`entries`**: Requires `null (codeCaptures c)` and `codeKind c == EntryCode`. Callback-specialized `$typed.mono.*` entries with captures and `JoinCode` blocks are skipped, even though `ProductReturns.hs` already supports both.
- **`site` & `readable`**: `ticked` only strips `Sequence EntryTick` (missing `Let` prefixes before the call, unlike `ProductReturns.site`'s `prefix`); `site` only matches `Match CaseMatch`; and `readable` misses `Match (FunctionMatch _)` left by inlined clause functions.

**Fix sketch:** Widen `scalar` to all 1-word value types (or check physical representation width), mirror `ProductReturns.hs`'s `entries` support for captured entries / `JoinCode`, and accept strict `Let` prefixes. Tail matches already consume evaluated locals through `readable`.

### 2. Conditional product eligibility in `Reuse.cheapBranches`

`LocalProducts.hs` relies on `Reuse.cheapBranches` to decide whether a conditional producer of a record/tuple can be packed into registers rather than allocated on the heap.

- **`cheap`**: Only accepts `Var`, `IntValue`, `BoolValue`, `EntryTick`, `BoolTest`, `RecordField`, `Let`, `If`, and binary `["+", "-", "*", "/", "==", "!=", "<", ">", "<=", ">="]`.
- **Excluded**: `StringValue`, `F64`/`F32` literals (`f64frombits`/`f32frombits`) and float-specific primitive names (ordinary binary operators are tested by name, without a type check), bitwise ops (`band`, `bor`, `bxor`), unary ops, and `Sequence`.
- **Effect**: Ordinary conditionals like `if c then (band x 15, y) else (0, y)` or a branchy `{x: F64, y: F64}` fail `cheapBranches` and may still allocate after lowering.

**Fix sketch:** Extend `cheap` to allow `StringValue`, float literal constructors, pure unary/bitwise/float primitives, and `Sequence` of cheap expressions.

### 3. `Core/Typed/Callback.hs` — Over-Restrictive `plain` and All-or-Nothing `KnownRec`

- **`plain` (via `safeKnown`)**: Only accepts `Int`, `Bool`, `String`, `F32`, `F64`, `Unit`, `TLayout`, tuples, and records. It excludes `I64`, `I32`, `Addr`, and non-linear ADTs / `List`. Passing a closure that captures an `I64` or a `List`/ADT to a higher-order function fails `safeKnown` (`UnsafeArgument`) and skips specialization, even though `localClosure` already has the broader `captureValue` check for direct calls.
- **`knownExpr` (`RecordValue`)**: Uses `mapM ... knownFn`, requiring *every* field in a record to be a `Known` function. A mixed dictionary/config record like `{ step = fn x -> x + 1, limit = 100 }` returns `Nothing`, so this route alone cannot specialize it. Direct projection can still remove the call. Keep non-function fields and their evaluations when rebuilding mixed records.

**Fix sketch:** Add `I64`, `I32`, `Addr` (and non-linear arrow-free types via `captureValue`) to `plain`/`safeValue`, and allow `KnownRec` to track the known-function subset of fields in a record rather than requiring all fields to be functions.

### 4. `Core/Typed/Inline.hs` — Top-Level 0-Arg Definitions Refused

- **`planInliningSelected` (`NullaryCallee`)**: Refuses every 0-arg top-level definition except bare `IntValue` literals (`constants`).
- **Effect**: Top-level `F64`/`F32`/`String`/`Bool` constants, nullary constructors, and top-level record-of-functions dictionaries (e.g., `ops = { inc = fn x -> x + 1, ... }`) never inline. This blocks both constant folding and callback specialization on top-level CAF dictionaries.

**Fix sketch:** Admit pure constant/constructor/closure-record nullary definitions in `constants` (bounded by small node count and no allocation/effects).

### 5. Typed fusion and downstream vector kernels

- **`combine`**: Guards with `op == op', op /= Fold`.
- **Effect**: Even though `site` already parses `Vector.Lin.fold` and carries `Maybe Expr` for `seed`, `Vector.Lin.fold f z (Vector.Lin.map g v)`, `Vector.Lin.fold f z (Vector.Lin.filter p v)`, `Vector.Lin.filter p (Vector.Lin.map g v)`, and `Vector.Lin.map g (Vector.Lin.filter p v)` are excluded by this rule. Separate traversals do not imply separate backing allocations.

**Correctness constraint.** Vector.Lin.fold returns both the accumulator and the input vector. Composing a mapper only into the fold step loses the transformed vector, and filtering must preserve the compacted contents. Preserve evaluation order, ownership, callback counts and trap behavior. Only eliminate the returned vector when its use is proven dead and its ownership is discharged.

**Correction.** The downstream pass in `Core/Opt/Vector.hs` already selected `WritebackFold` for eligible uncaptured integer map/fold pairs and `FusedPipeline` for eligible mixed filter chains. Inspect the emitted kernel before counting a missed traversal. The remaining case addressed here uses captured map or fold arguments.

---

## Medium Impact

### 6. `Core/Typed/ProductReturns.hs` & `Core/Typed/LocalProducts.hs`

- **`ProductReturns.made`**: Does not recognize `PlannedUpdate` (`{ s | x = s.x + 1 }`), so helpers returning a record update on every path are not admitted for multi-register returns.
- **`ProductReturns.site` and `readable`** already handle a tail case through an evaluated local. A direct call as a `MatchTail` argument fails typed verification. A valid missed site is a direct projection of a one-field record returned by a call. Updating an entire returned record remains a separate problem.

- **`LocalProducts.written`**: Matches `Construct`, `TupleValue`, and `RecordValue`, but misses saturated `Apply (Global ctor) args` (unlike `FieldWorkers.built`, `ProductReturns.made`, `VariantReturns.constructed`, and `CaseKnown.known`).

**Fix sketch:** Admit `PlannedUpdate` in `ProductReturns.made` (splitting updated vs. preserved fields) and `readable`, specialize direct field reads, and recognize saturated global constructors in `LocalProducts.written`.

### 7. `Core/Typed/CaseKnown.hs` & `Core/Typed/FieldWorkers.hs`

- **`CaseKnown.hs`**:
  - `RecordField base [field]` only folds single-segment field reads, skipping nested projections `r.a.b` (`RecordField base (f:rest)`).
  - `leaf` handles `MatchTail` inside a scrutinee but not non-tail `Match`.
  - `exposeCell` only floats `Let` prefixes out of `Construct` when `any callbackField xs`, skipping non-callback constructors, records, and tuples.
- **`FieldWorkers.hs`**:
  - `built` rejects out-of-alphabetical-order `RecordValue` unless `all (quiet . snd) fs` (where `quiet` only accepts `safePrimitives` on scalars). E.g., `{ y = foo x, x = bar x }` stays boxed at a call site unless fields are let-bound in evaluation order.
  - `atom` does not recognize float literals (`f64frombits`/`f32frombits`).

**Fix sketch:** Peel multi-segment `RecordField` projections in `CaseKnown`, handle non-tail `Match` in `leaf`, hoist out-of-order `RecordValue` expressions into `Let` bindings in source order in `FieldWorkers.built`, and include float literals in `FieldWorkers.atom`.

---

## Codegen SSA Passes

### 8. Mixed numeric loops

The native IR uses `TVal` for float bits. There is no `TF32` type. The `TF64` and `TRaw W64` arithmetic in `Codegen/IR.hs` belongs to the Sol JIT profile. Widening `splittable` for those types would not improve native FP-RISC. Keep the existing restrictions on derived addresses and product values.

`Codegen/Simplify.hs` gates raw integer loop versioning on W64. Within a versioned loop, sink a pure F32 or F64 binary operation into its only consuming successor when the path is clear of effects. This saves work on the other path. The existing inline integer conversion handles F64. F32 conversion still uses the runtime. RV32 gains local product elimination independently of this pass.

### 9. `Codegen/Simplify.hs` — `fuseFloatTrees` & `hoistVariantDispatch`

- **`fuseFloatTrees`**: Clears both the F64 and F32 candidate maps on any instruction where `opEffect op /= Pure` (including `OLoad`, `OSafepoint`, and `OArithVal`). An interleaved load (e.g., `a[i] * b[i] + c[i]`) or safepoint breaks float-tree fusion within the same block.
- **`hoistVariantDispatch`**: `linkTest` requires each chained `else` block to contain *only* the single instruction `[Instr (Just (p, TPred)) op]` with `null (bParams b)` and `predCounts == 1`. Any `OSafepoint`, constant materialization, or helper pure instruction in an `else` block terminates the `OVariantOf` hoist chain early.

**Fix sketch:** In `fuseFloatTrees`, preserve candidate maps across plain loads and pure operations only. In `hoistVariantDispatch`, retain every pure prefix in its original block and replace only the final test. The original rewrite replaces the entire instruction list. Keep safepoints as barriers, since they may deschedule actors and affect fuel. Never relax the matcher alone.

---

## Implemented scope and verification

| Area | Change and boundary | Check |
|---|---|---|
| Projections and products | Peel nested fields through known records. Admit string literals and bitwise AND, OR and XOR in cheap branches. Keep unknown sibling computations. | The RV32 nested and conditional probes contain no allocation call. |
| Constants and dictionaries | Substitute type-matched Bool, String and literal float bit conversions. Select a projected closure from a dictionary of up to eight closed functions. Whole dictionaries and arbitrary initializers stay intact. | The RV32 dictionary probe contains neither an indirect application nor a call to construct the dictionary. |
| RV32 and mixed loops | Enable local scalar replacement on eligible RV32 targets without enabling reuse or register packs. Sink branch-specific float arithmetic in the W64 versioning pass. | `RawInts` tests a fit branch with and without fuel. RV32 numeric checks pass under QEMU. |
| Return workers | Accept tagged F32, F64, I32 and I64 variant payloads and preserve strict let prefixes. Read a one-field record directly through its scalar worker. Public entries remain boxed. | `TypedVariantReturns`, `TypedProductReturns` and an AArch64 call to the Option F64 worker. RV32 retains its existing return ABI. |
| Vector kernels | Extend the checked pipeline to captured map/fold pairs with matching element types, an acyclic safe callback graph and bounded arguments. | Fused and unfused runs both return 41, mapped endpoints 3 and 6, and seed 5 for empty input. |
| SSA | Retain arithmetic candidates across a plain load. Reuse the variant tag through pure prefixes, keeping the prefix in its original block. | `TypedIR` checks live prefixes, reads and safepoint barriers for both changes. |

Run `./fpr sol tests/sol-checks/optimizer-probes.sol` after rebuilding. The first 13 focused Cabal suites were InlineCalls, OptRegression, TypedFieldWorkers, TypedCalls, TypedCallbacks, TypedProductReturns, TypedLocalProducts, TypedVariantReturns, RawInts, TypedReuse, TypedCore, TypedIR and LoopOptimize. Another 14 suites passed, including TypedTraps, TypedUnits, LowerTyped and ScalarVectorRead. Both Sol checks passed, including the vector and local product opt-outs. The sibling print appeared exactly once. A division callback remained outside the fused kernel. The remaining fix sketches above are hypotheses, including wider captures, general record updates and F32 conversion.

The Spectre MPU proposal in HDL records the QEMU replay against the field-worker baseline. The complete QOS process test used 0.58% more modeled dual cycles. It retired 1,823 fewer instructions, but modeled cache fills rose from 4,298,063 to 7,090,250. At eight cycles each, the extra fills cost 22,337,496 cycles, slightly more than the total regression of 21,836,963 cycles. The classifier saved 0.62% of modeled dual cycles with identical retired instructions. The isolated conditional pair loop saved 92.0%. The application results are sensitive to cache placement.
