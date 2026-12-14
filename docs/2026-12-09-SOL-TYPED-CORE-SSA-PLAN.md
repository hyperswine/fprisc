# Sol on typed Core, and SSA in its JIT: a plan (9 December 2026)

Kind: plan. A phased plan for moving Sol onto the native compiler's typed Core
and adding SSA to the Sol JIT. Grounded in `origin/main` at `d9925456`
(9 December 2026). Nothing here is implemented; every step, size and
recommendation below is a proposal. Items marked **unverified** were not
confirmed against the code.

**Decision, 14 December 2026.** Native FP-RISC and Sol will share
`Core.Typed.Pipeline` and [`Codegen.IR`](../compiler/Codegen/IR.hs).
This amendment replaces the original separate Sol SSA proposal. Sections
1–3 describe the original baseline. The [delivery plan](2026-12-14-CODATA-SOL-DELIVERY-PLAN.md)
coordinates this migration with codata.

## 1. Corrections to the earlier summary

Three claims in the earlier summary do not hold on the current code.

- **Strings already agree.** Sol counts UTF-8 bytes like native since 27 Nov
  (`docs/2026-11-27-SOL-BYTE-STRINGS.md`); the parity check is
  `tests/sol-checks/fmath-parity.sol` over `tests/fmath/strings.{fpr,sol}`.
  What still differs is the representation, and that parity rests on
  hand-written corpora.
- **Sol bytecode is already a register machine** (`Sol/Bytecode.hs`:
  `Arith2 ArithOp Reg Reg Reg`, frames sized by `fnSlots`). SSA would not
  introduce register bytecode. The gap is that slots are never reused:
  `freshReg` only counts up, so a frame is as big as the number of
  intermediate values.
- **Native is not fully on typed Core yet.** `Core.Typed.Erase` is still needed
  (`docs/2026-12-07-PIPELINE-STEP-6-NO-ERASED-OPTIMIZER.md`), and ARC still
  lowers from named Core. So Sol should join at the typed pipeline's erase
  boundary, not at an imagined end state.

Two facts shape the plan. Sol already shares the frontend, the inference engine
(`Infer`, through `Sol.Infer`'s `solProf`) and the erased Core type
(`Core.Syntax.Core`) with native. And the JIT's SSA does not need typed Core,
because `JitCore` already produces a typed closure.

## 2. Today: two pipelines

| Stage | Native (`compiler/`) | Sol (`sol-vm/Sol/`) |
|---|---|---|
| Modules | `Modules.loadProgram`, per-unit hash anchors | `Main/Imports.hs` and `Mod.hs` splice modules into one `STop` list |
| Effects | Effects check in `Compile.hs` | `checkEffectsIn`, then `lowerEffectsTraced` (`Main.hs` 792 to 803), which makes `>` and `>!` statements transactional |
| Preconditions | `Precond` | `applyPreconds` (`Main.hs` 813). Since 26 Nov Sol runs it too. |
| Inference | `Infer.inferTopsChecked (Namespace rootHash) aotProf`: captures evidence | `Sol.Infer.inferResult = inferTopsResult Nothing solProf`: no evidence. `inferSession` for the REPL. |
| Typed Core | `Frontend.Desugar.Typed.prepareChecked`, then `Core.Typed.Pipeline` (`closeProgram` and the passes) | None. Types are dropped after inference. |
| Structures | `specializeCheckedSource` | `Struct.specialize`, then `erasePSig` |
| Safety, linearity | `checkSafety`, `buildLinInfo` and `checkLinearity` | The same functions, plus `liSigs` from inference and `builtinLinShapesFor solBuiltins` |
| Lowering | Typed passes, `Core.Typed.Erase`, `Codegen.LowerTyped`, `Codegen.Expression` builds the SSA CFG | `Frontend.Desugar.compileTop`, `liftFix`, then `Sol.Lang.decodeProgStrings` (`Main.hs` 941) |
| Optimization | `Monomorphize`, `Callback` and `Specialize`, `Inline`, `CaseKnown`, `Normalize`, `Fusion`, `Trmc`, `Reuse` and more | `Sol.Specialize.specializeFunctions` (skipped by `FPR_NO_SPEC=1`) |
| Back end | `Codegen.IR`, `Selected`, `Allocate`, `Target.{A64,X64,RV}` | `Sol.Bytecode.compileProg`, run by `Sol.VM` (`execFn`, `runLoop`); JIT in `Sol.HandJIT` |

Sol's only call into the legacy desugarer is `Main.hs` line 941, and it is the
last non-native user of `compileTop`. That matters for consolidation Step 1
(`docs/2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md`), which wants
`Legacy.compileGroup` and `liftFix` gone.

## 3. Where meaning differs

| Topic | Native | Sol | Status |
|---|---|---|---|
| String length and index | UTF-8 bytes | UTF-8 bytes since 27 Nov. `VString` keeps a Haskell `String` plus a byte index; invalid bytes are lone surrogates U+DC00+byte. `decodeProgStrings` decodes literals once after lifting. | Agrees. Representation differs. |
| `Int` | Exact; `OArithVal` promotes to bigint | `VInt Integer`, exact | Agrees in the interpreter |
| `Int` in the JIT | n/a | i64 words. Overflow poisons the fuel cell (`fuelOverflow`) and the VM reruns the scheme in the interpreter. | Sound by design |
| `Int` division | Floored (D8) | Floored in the VM (`ODiv` uses `div`) and in the JIT assemblers. The `HandJIT.hs` header says quot: stale comment. | Agrees. Fix the comment. |
| Floats | `F64` and `F32` native | `VNum Double`; `fmath-parity` covers the maths functions and bits. `Val.veq` still equates `VInt` with `VNum`, which a typed program cannot produce. | Agrees where tested |
| `==` on floats inside structures | Refused at compile time (`tests/conformance/eq-float-structure.refused`), because the runtime compares by header | `Val.veq` compares structurally | **Unverified**: does Sol refuse it? |
| Type ids | Content-addressed | Per run: `collectCons` from 10, `collectShapes` from 100 | By design; tids must stay out of any comparison |
| Top-level values | Not checked here | Bytecode `globalValue` emits `Call` for an arity-0 global at every reference, so a CAF is recomputed (the Sol review lists it) | Add a conformance case |
| Clone discovery | Checked recipes (`specializeCheckedSource`) | Sol discovers its own clones (ONE-LOWERING doc) | Typed Core removes this |
| Actors | Regions and ARC, deep copy on send | GHC green threads (`Sol/VM/Actors.hs`); no copy, `drop` and `keep` are no-ops | Runtime difference; static send rules live in the checker |
| Effects | No transactions | Transaction, deferred effects, journal (`Txn.hs`, `TxnState.hs`), capabilities (`Cap.hs`) | Sol-only layer; stays outside Core |

The conformance suite (`tests/conformance`, 107 files) runs natively only.
`tests/sol-checks/conformance.sol` says so in its header, and core spec Q6 and
section 5.5 name running it on Sol as the next step. That is the cheapest way
to find the rest of the drift, so it goes first.

## 4. Typed Core for Sol

Target flow:

```text
Sol source                Main/Imports, Mod, Slice
   |
Shared frontend           Effects, Precond, Infer with evidence
   |
   +----> Old path (behind the flag, for now): compileTop, liftFix, decodeProgStrings, Sol.Specialize
   |
Typed Core                prepareChecked, closeProgram, a pass subset
   |
Core.Typed.Erase          with a Sol Layout (per-run tids)
   |
   +<---- the old path rejoins here
   |
Sol.Bytecode.compileProg  unchanged
   |
Sol.VM                    unchanged
   |
   +----> JIT tier (hot scheme call): JitCore -> Codegen.IR (Sol profile) -> shared passes -> in-memory emitter
```

The seam is `Main.hs` line 941. Everything before it stays; the bytecode
compiler and VM do not change. Typed closures already erase to
`CApp (CVar label) captures` (`Core/Typed/Erase.hs` line 89), the same
partial-application shape that `MkPap` and `Apply` expect. The `Layout` record in
`Erase` (`constructorLayout`, `recordLayouts`, `constructorI64`) is where Sol's
per-run tids go in.

| Sol-only construct | Today | What typed Core needs |
|---|---|---|
| `>`, `>!` statements (`TEval`) | `Infer` rewrites `TEval` (`ipTopEvals`); `numberEvals` (`Main/Statements.hs`) turns it into zero-arity binds after inference | `prepareChecked` reads only `TBind` and `TSig` tops (`Typed.hs` 136 to 140), so evals would be lost. Number them before inference, or teach `prepareChecked` about them. |
| Effects and transactions | `lowerEffectsTraced` runs on source before inference | Nothing. Typed Core sees ordinary calls to primitives typed by `solBuiltins`. |
| Closures | `liftFix` lifts lambdas; `MkPap` and `Apply` | Nothing. `Core.Typed.Close` plus `Erase` give the same shape. |
| Actors, capabilities, live views | HAL primitives (`Hal.hs`, `VM/Actors.hs`, `Web.hs`, `Cap.hs`) | Nothing in Core. They are opaque builtin types and primitive references. |
| Native-only nodes | n/a | Typed Core has `ReuseCell`, `SetField`, `ListBuilder`, `LocalPack`, `CallRegion`, `VectorBuild`. The VM has no ops for them, so reuse, TRMC, product-return, owned-list or map, field-worker and region passes must be excluded for Sol. |
| String literals | Shared lexer stores UTF-8 bytes; `decodeProgStrings` decodes | Nothing. `Erase` keeps the bytes, so `decodeProgStrings` still applies. |
| Modules | Spliced into one program | One unit and one `Namespace`, derived from the program digest. No per-unit linking needed. |
| REPL sessions | `inferSession` reuses schemes, but only when capture is `Nothing` (`Infer.hs`, `eligible`) | Evidence capture and sessions are exclusive today. Keep the REPL on the old path. |
| `# sol:notypes`, `SOL_NOTYPES` | Skips inference entirely | Cannot use typed Core. It stays on the old path for as long as it exists. |

The pass subset is new design, not an existing switch: `Core.Typed.Pipeline`
takes a `CallbackMode` and nothing else today. The Sol subset is `closeProgram`,
`Monomorphize`, callback specialization (`SpecializeCallbacks`), `Inline`,
`CaseKnown` and `Normalize`, driven by an explicit pass list. (**Unverified**:
whether native's TRMC or reuse passes can be switched off cleanly.)

## 5. Typed Core steps

| Step | Size | What | Files | Gate | After |
|---|---|---|---|---|---|
| T1 | M | Run `tests/conformance` on Sol and record known failures. Build once natively, run once under `fpr sol`; skip `.refused` cases by comparing compile output. | `tests/sol-checks/conformance.sol`, `tests/sol-checks.tsv`, `tests/sol-checks-known-failures.tsv` | Every case passes or has a row with a reason | none |
| T0 | M | Differential harness for old vs new lowering: run a corpus under both, compare stdout, exit code and disassembly (`Bytecode.disasm`). | new `tests/sol-checks/sol-lowering-differential.sol` | Corpus: `tests/sol-checks`, `sol/examples`, `tests/conformance`. Diffs whitelisted with reasons. | none |
| T2 | S | Capture evidence for Sol behind `SOL_TYPED_CORE=1`: call `inferTopsResult (Just ns)`. Assert `prepareChecked` succeeds on the corpus. No lowering yet. | `Sol/Infer.hs` (new `inferChecked`), `Sol/Main.hs`, `Sol/Cache.hs` (add the flag to the cache options list) | `prepareChecked` succeeds on every non-notypes corpus program | T0 |
| T3 | S | Make evals visible to typed Core (number before inference). | `Sol/Main/Statements.hs`, `Sol/Main.hs` | Statement results and order identical on the corpus | T2 |
| T4 | M | New Sol lowering module: `prepareChecked`, `closeProgram`, the pass subset, `eraseFunction` with a Sol `Layout`, producing the `Prog` that `compileProg` takes. Replaces line 941 under the flag. | new `Sol/TypedLower.hs`, `Core/Typed/Pipeline.hs` (pass list), `Sol/Main.hs` | T0 differential green with `Struct` and callback specialization still on the old code | T3 |
| T5 | M | Structure specialization from checked recipes, replacing `Struct.specialize` and `erasePSig` for the typed path. | `Sol/Main.hs`, `Frontend/Desugar/Typed.hs` | `tests/sol-checks` structure cases and the statements-with-wrappers case from the ONE-LOWERING doc | T4 |
| T6 | M | Flip the default for scripts. Old path stays one release as the oracle. | `Sol/Main.hs`, `Sol/Cache.hs` | Full sol-checks, plus compile-latency within budget (see measurement) | T5, T1 |
| T7 | M | Move callback specialization to typed Core and delete `Sol.Specialize` (228 lines). | `Sol/Specialize.hs`, `Core/Typed/Callback` | Differential and runtime benchmarks unchanged | T6 |
| T8 | M | Delete `compileTop`, `liftFix` and `decodeProgStrings` once the old path goes. Coordinate with consolidation Step 1. | `Frontend/Desugar.hs`, `Sol/Lang.hs`, `Compiler/Native/Core.hs` | No importer left | T7, T9, untyped migration |
| T9 | L | REPL on typed Core: let `Infer.Session` carry evidence, or decide the REPL stays old. | `Infer/Session.hs`, `Infer.hs`, `tests/SolReplIncremental.hs` | Incremental reuse counts unchanged | T6 |

## 6. SSA in the JIT

| | |
|---|---|
| Size today | 1,624 lines: `JitCore` 431, `HandJIT` 389, `JitIR` 417, `AsmX64` 201, `AsmA64` 186 |
| What it compiles | List `map`, `filter`, `foldl` and the Vec duals (`vecmap`, `vecfilter`, `vecfold`, `vecmapr`). Pure arithmetic Core only, closed over other such functions. |
| When it fires | `VM/Vector.hs` `viaJit`: the list is all unboxed ints and at least `jitThreshold = 64` long; otherwise the interpreter runs it |
| Types | `JitCore` infers `JTy` per call site (`JB` bottom, `JI` exact i64, `JD` f64, `JW` ambiguous). The checker's types are not used. |
| IR | `JitIR`: a stack machine of 64-bit words; the machine stack is the operand stack. Its own header says it is not the fastest shape. |
| Fallback | Overflow, division by zero and `error` poison the fuel cell (`fuelOverflow`, `fuelPoison`, `fuelTrap`). The VM then reruns the whole scheme in the interpreter. |
| Other tier | `Sol/Gpu.hs` reuses the same pure fragment (`glslOfFn`); f64 only, n >= `SOL_GPU_MIN` |

Deopt is already solved, and it stays: a kernel is pure, so rerunning the whole
call is sound. That invariant (no effects, no allocation in compiled code) is
what any wider fragment must keep.

### Shared SSA contract

Native lowering and the Sol kernel adapter both produce the same
`Codegen.IR` functions, blocks, parameters, values and operations.
The compiler library owns the representation and passes. Sol depends on
that library. Keep VM state and interpreter re-entry in Sol. Ordinary
scripts still execute register bytecode. Only eligible pure kernels
enter SSA in the JIT.

| Concern | Shared implementation | Profile-specific responsibility |
|---|---|---|
| Checked source | Typed Core, closure conversion, specialization and pass driver | Sol statement identity, transaction boundaries and runtime layouts |
| SSA | Block parameters, typed operations, control flow, verifier and reference evaluator | Legal representations and operations, entry and exit conventions |
| Optimization | Simplification, constant folding, copy propagation, dead-code elimination, common subexpressions and interval analysis | Each profile enables only passes proved valid for its operations |
| Machine code | Selection rules where compatible, liveness, register allocation and instruction encoders | ABI, reserved registers, relocations, native artifacts or executable memory |

Represent checked arithmetic, fuel exhaustion and exits explicitly in
the shared IR. A native trap, wrapping arithmetic and a Sol fallback have
different observable results. Preserve native behavior. For Sol, return a
reason to the VM and restart the original pure kernel with the interpreter
when required. Never replay an effectful operation. The verifier must
reject a profile mismatch. Folding, elimination and motion must preserve
the order of possible failures and fuel charges. Test a dead result that
still triggers fallback. Include profile, target and IR version in cache
keys for compiled kernels.

## 7. SSA steps

| Step | Size | Change | Acceptance |
|---|---|---|---|
| J0 | S | Measure JIT off and on with GPU off. Separate conversion, compilation, execution and fallback. | Store the baseline for jit, bench, mlpipe and physics. Use it to prioritize work and gate rollout. |
| J2 | L | Add explicit profiles to the shared IR, verifier and evaluator. Lower one integer map from JitCore, then cover all existing kernels. | Compare interpreter, stack JIT and shared evaluator. Test overflow, negative division, zero divisors, floats, fuel and traps. Reject invalid IR. Keep native corpus green. |
| J3 | M | Enable shared optimization passes one at a time. Extend shared analyses for new operations. | Compare outcomes and fallback reasons before and after each pass. Check operation counts and native regressions. |
| J4 | L | Reuse selection, allocation and encoders. Add in-memory output and Sol calling conventions. | Verify ARM64 and x86-64 against the interpreter, including spills and exits. Report J0 comparisons and run the native pipeline corpus. |
| J1 | M | After T6 and J2, feed checked binder types to kernel lowering. Retain JTy inference temporarily as a cross-check. | Resolve every disagreement before removing redundant inference. |
| J5 | M | Switch the JIT default after J1 and J4. Remove the stack IR and emitters once parity and performance hold. | No remaining stack JIT callers, no second SSA implementation, no unexplained regression against J0. Retain bytecode fallback. |
| J6 | L | Optional wider compilation of hot functions. | Consider only if J4 profiling shows substantial time outside existing kernels. |

If the shared path misses the performance gate, keep the current JIT
default and investigate the measured cost. A separate SSA fork would
require a new design decision.

One small, separate step: reuse bytecode slots by liveness in `Sol.Bytecode`
(`cNext` never decreases today). It needs neither typed Core nor SSA. Size S,
gate: compile and warm-start timings.

## 8. Testing and side-by-side running

- **Flag:** `SOL_TYPED_CORE=1` selects the new lowering until T6. It goes into
  the cache option list in `Sol/Cache.hs` (next to `SOL_NOTYPES`,
  `SOL_NO_SAFETY` and `FPR_NO_SPEC`), so the two paths never share an entry.
- **Old versus new:** T0 compares stdout, exit code and disassembly. Tids differ
  by design, so compare after renaming them.
- **Native versus Sol:** T1 runs `tests/conformance` on both. `fmath-parity.sol`
  and `config-differential.sol` stay as they are.
- **Core cases to add on both sides:** Int promotion boundaries, floored
  division, `Bytes`, string slicing inside a character, CAF recomputation,
  `==` on floats in structures.
- **JIT:** `SOL_JIT=0` versus `1` on every kernel, the shared Codegen evaluator versus the
  interpreter, and the cross-ISA check.
- **Haskell unit suites:** `tests/TypedCore.hs` and `tests/TypedProgram.hs`
  already cover typed Core; add `tests/SolTypedLower.hs` and
  `tests/SharedJitIR.hs` (new).
- **Native regression:** the pipeline corpus (`tests/pipeline/corpus.json`)
  after the `Pipeline` pass-list change, because that edit touches native code.

## 9. Measurement plan

| What | Existing tool | Before and after |
|---|---|---|
| Sol compile latency | `SOL_TIMINGS=1` phase times (`Sol/Cache.hs`); `SOL_CACHE=0` for a full compile | 29 Oct baseline: hello 11.9 ms warm, about 96 ms with `SOL_CACHE=0` (`docs/archive/2026-10-29-SOL-STARTUP-ANALYSIS.md`). Re-measure on the same box, 30 runs, median. |
| Compiler allocation | `tests/sol-checks/compile-budget.sol` with `tests/compile_budget.json`; 10% margin | It covers `hello`, `pos1` and `std-live` natively, not Sol. Add a Sol program; keep the 10% rule. |
| JIT speed | `sol/examples/jit.sol`, `bench.sol`, `mlpipe.sol`, `physics.sol` | Q20 figures with `SOL_GPU=0` (21 Nov): bench 257 ms, mlpipe 1,282 ms, jit 28 ms, physics 29 ms. Re-run before J2. |
| Interpreter speed | `sol/examples` pos, prolog, dtree, bboard, mandel | For the T-steps and the slot-reuse step. No stored baseline: record one in T0. |
| Native | `bench/*.json` (native only), pipeline corpus, `codegenRev` | Unchanged. Confirms the `Pipeline` edit is neutral. |

The `bench/` JSON files are all native. A Sol file in the same shape (host,
samples, median) would be new.

## 10. Risks

| Risk | Why it is real | Mitigation |
|---|---|---|
| Compile latency | A native hello compile allocates about 3.0 GB on x86-64 Linux (`compile_budget.json`); Sol's cold compile is around 100 ms | Pass subset only; cached prelude (`Sol.Cache.cachedPrelude`); gate T6 on the measurements |
| Two paths forever | `notypes` scripts and the REPL cannot use typed Core | Decide their fate (open decisions); keep the old path only for them |
| Native moves underneath | Steps 5 to 7 of the consolidation are in flight; `Erase` is kept only because something needs it, and Sol would be a main reason | Agree with the native owners that `Erase` stays while Sol uses it |
| Native-only passes leak in | Typed Core nodes with no VM op | Pass list as data, verified by `Core.Typed.Verify` |
| Preamble and prelude differ | `Sol/Preamble.hs` (536 lines) duplicates `Vector 1`, `MutMap 1` and `FixedMap 1`; core spec plans to delete the duplicates | Do that first or in T2; typed prepare needs every global typed |
| JIT cross-ISA | Two assemblers; the check script named in `HandJIT.hs` is missing | J4 restores a runnable check |

## 11. Effort and order

Sizes: S is one module and its test; M is a new module or a change across two
or three, with a differential gate; L needs cross-ISA or cross-package
verification. There are no hour estimates because nothing in the repo supports
them.

1. T1 and T0 first, and J0 alongside them. They need nothing else and show how
   large the drift really is.
2. T2, T3, T4, T5, T6: the typed Core chain, each independently mergeable
   behind the flag.
3. J2, J3 and J4 can start after J0 using the current typed JIT closures.
4. J1 joins T6 and J2. J5 requires J1 and J4. Complete T7 and the REPL
   migration T9 and resolve untyped scripts before deleting old lowering in T8.
5. J6 only if the J4 numbers say the time is outside the recursion schemes.

## 12. Open decisions

| Decision | Recommendation |
|---|---|
| Scope: scripts only, or REPL and `notypes` too? | Scripts first. The REPL waits for T9. Retire the `notypes` pragma, or accept the old path for it. |
| Which native-only conformance cases may Sol skip? | Allow a skip only with a recorded reason, in the same TSV style as known failures. |
| How long to keep the old lowering? | One release behind the flag, then delete `compileTop` and `liftFix` with consolidation Step 1. |
| Should Sol refuse `==` on float-holding structures like native? | Yes if the refusal is a language rule; check where it lives first, then add the case. |
| Widen the JIT beyond recursion schemes? | Not yet. Decide after J0 and J4. |
