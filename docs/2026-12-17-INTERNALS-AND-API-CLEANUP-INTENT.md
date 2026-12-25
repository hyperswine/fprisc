# Compiler, runtime and std API cleanup: intent (17 December 2026)

See the [18 December implementation notes](2026-12-18-ABI-AND-CACHE.md) for updated evidence on phases 1 and 2. The original assessment of the ARC pipeline below was incorrect.
Phase 3 was built on 25 December 2026, on recommendations D1 and D2: [the std error policy](2026-12-25-STD-ERROR-POLICY.md).
Kind: intent. Nothing here is implemented: no compiler, runtime, std or test code changes have been made. This document records the cleanup scope, current state in the tree, phased execution order, and open decisions before any implementation begins.

Written against `fprisc` `3ece326d` (17 December 2026).

Related documents:
- [Overlapping APIs review](2026-12-15-OVERLAPPING-APIS-REVIEW.md) — user-facing duplication across FP-RISC and QOS.
- [Unified MVU drivers proposal](2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md) — consolidating the four MVU frameworks into `std/mvu`.
- [Pre-1.0 API and bug audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md) — API freezes and known bugs ahead of 1.0 (including `fprc` symlink removal, N3, done 25 Dec 2026).
- [V1 ARC amendment](2026-11-25-V1-ARC-AMENDMENT.md) — removal of `--arc`.
- [V1 release criteria](2026-12-03-V1-RELEASE-CRITERIA.md) — 1.0 freeze boundary.

## 1. Goal and non-goals

The goal is to reduce maintenance drag, dead surface area, and API inconsistency across the compiler, C runtime, `std/` library, and repository layout without disrupting active 1.0 work. Specifically:

1. Remove code that is already retired by policy (`--arc` pipeline) or reduced to a single-function stub (`Core/Opt/PairReturns.hs`).
2. Prune settled `FPR_NO_*` rollback switches and reduce manual `codegenRev` / cache-key sprawl.
3. Break up the largest monolithic compiler and runtime files (`Effects.hs` and the `.inc`-aggregated C translation units) so edits, reviews, and incremental builds stay localized.
4. Settle `std/` error-handling conventions (panic vs. `Result` vs. `Option`) before the 1.0 API freeze.
5. Tidy minor repository-layout and tooling cruft (`scripts/` vs. `tools/`, `sol-vm/` boundaries, root `cabal.project*` files).

Non-goals:
- No language-semantic changes, new optimizer passes, or runtime behavioral changes beyond removing already-rejected flags and settled rollback paths.
- No re-litigation of user-facing API overlaps already covered in `2026-12-15-OVERLAPPING-APIS-REVIEW.md` or `2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md`.
- No restructuring of `core/builtin.fpr` (543 lines) and `core/prelude.fpr` (660 lines), which were verified to be cleanly layered rather than duplicated.

## 2. Where things stand in the code

### 2.1 Retired and dead code still wired in

- **Retired `--arc` pipeline:** `compiler/Compiler/Compile/Target.hs:67` already rejects `--arc` with `"--arc was removed by the ARC amendment (25 Nov 2026): use --raw for the raw ABI (--lib, --export, machineInterrupt); a --heap-budget library unit manages its own memory without a flag"`. Despite that hard error, the old implementation remains compiled and wired into the driver:
  - `compiler/Arc.hs`, `compiler/Arc/Products.hs`, `compiler/Arc/Uniform.hs`
  - `machine/builtin/arc.c` (302 lines)
  - `tgtArc`, `oArc`, `OwnershipProgram`, and `lowerUnitWithEntries` branches in `compiler/Compiler/Compile/Target.hs`, `compiler/Compiler/Compile/Emit.hs` (lines 15, 23, 290, 345, 372, 408), and `compiler/Compiler/Compile/Support.hs` (line 65).
- **Residual erased-pass stub:** `compiler/Core/Opt/PairReturns.hs` exports a single helper (`module Core.Opt.PairReturns (productWorkerWidth) where`, line 5). Seven modules still import it (`Core/Typed/VariantReturns.hs`, `Core/Typed/ProductReturns.hs`, `Codegen/Expression.hs`, `Codegen/LowerTyped.hs`, `Compiler/Remarks.hs`, `Interrupt.hs`, plus `Codegen.hs` re-exporting `productBackendWidth`). The helper belongs with the typed-return / codegen layout module rather than an empty optimizer pass file.

### 2.2 Feature-flag, rollback-switch, and cache-key sprawl

- **166 unique `FPR_*` symbols/env vars** exist across `compiler/` and `runtime/`.
- **22 `FPR_NO_*` rollback switches** remain live in the compiler and runtime:
  `FPR_NO_ASSUME`, `FPR_NO_BLOCK_CACHE`, `FPR_NO_BUMP_ALLOC`, `FPR_NO_F64_INLINE`, `FPR_NO_FIELD_WORKERS`, `FPR_NO_INLINE`, `FPR_NO_KEYED_LIST_FOLD`, `FPR_NO_LOOP_REGIONS`, `FPR_NO_MAP_LOOKUPS`, `FPR_NO_OWNED_MAP_FOLD`, `FPR_NO_PAIR_RETURNS`, `FPR_NO_RUN_CACHE`, `FPR_NO_SHALLOW_STACK`, `FPR_NO_SNOC_FOLD`, `FPR_NO_SPEC`, `FPR_NO_TICK_BATCH`, `FPR_NO_TICK_WEIGHT`, `FPR_NO_TYPED_CASE`, `FPR_NO_TYPED_REUSE`, `FPR_NO_TYPE_SPEC`, `FPR_NO_X64_RA`, `FPR_NO_X64_SPLIT`.
- Each switch adds fields to `compiler/Compiler/Options.hs` (`cgTrmc`, `cgTickBatch`, `cgTickWeight`, `cgPairReturns`, `cgFieldWorkers`, `cgTypedReturns`, `cgTypedReuse`, `cgLocalProducts`, `cgMapLookups`, etc.), cache-key suffixes (`-notrmc`, `-notickbatch`, `-notickweight`, `-nopairret`, `-nofields`, `-notypedret`, `-notypedreuse`, `-nolocalproducts`, `-nomaplookups`), and fallback codegen branches that are rarely tested once a pass settles. Note that `FPR_NO_LOOP_REGIONS` is still actively useful for diagnostics (see `2026-12-16-LOOP-REGIONS-LARGE-STATE.md`) and should not be grouped with settled passes.
- **Hand-bumped `codegenRev`:** `compiler/Codegen.hs:63-64` defines `codegenRev = 314`, consumed by `compiler/Publish.hs` (`.fpr/publications.<os>-<arch>-cg314.tsv`), `compiler/Compiler/Compile/Target.hs:211` (`"g" ++ show codegenRev ++ ...`), and `compiler/Compiler/Compile/Emit.hs:600` (`.abirev`). Relying on a manual integer bump risks stale build caches whenever an ABI or codegen change forgets to increment it.

### 2.3 Monolithic compiler and runtime files

- **Compiler (`71,743` lines of Haskell total):** `compiler/Effects.hs` is **3,333 lines** (160 KB) — more than twice the size of the next largest Haskell module (`compiler/Frontend/Parser.hs` 1,617 lines; `compiler/Precond.hs` 1,571; `compiler/Codegen/Target/A64.hs` 1,376; `compiler/Codegen/Target/X64.hs` 1,365; `compiler/Cost.hs` 1,329; `compiler/Infer.hs` 1,263), even though named effects are opt-in (`profile base, effects.`).
- **Runtime (`17,701` lines of C/headers total):**
  - `runtime/runtime.c` (1,126 lines) `#include`s six `.inc` files into a single ~7,589-line translation unit: `regions.inc` (1,726), `prims.inc` (1,477), `xfer.inc` (1,177), `numeric.inc` (1,057), `bigint.inc` (660), `logs.inc` (367).
  - `runtime/actors.c` (1,293 lines) `#include`s four `.inc` files into a single ~5,771-line translation unit: `actors_api.inc` (1,456), `actors_sched.inc` (1,138), `actors_sys.inc` (1,044), `actors_chan.inc` (840).
  - `runtime/vec.c` (1,703 lines) and the shared header `runtime/fpr.h` (1,290 lines) are also large single files.

### 2.4 `std/` API error-handling consistency

- Across **84 `std/*.fpr` modules**, **19 call `error "..."`** (hard panic / actor trap) on runtime or I/O failures.
- Older modules expose paired panic + `Result` twins (`KvLog.put`/`tryPut`, `KvLog.sync`/`trySync`, `Poller.await`/`awaitResult`, `Actor.sendOrDie`/`send`, `TypedActor.callOrDie`/`callSure`, `Hosted.after`/`tryAfter`), whereas newer modules (`std/transport`, `std/jsondoc`, `std/journal`) return `Result` consistently.
- Accessors split between `Option` (`std/json`, `std/map`) and `Result` (`std/jsondoc`) for missing/mismatched lookups.
- **State on 25 December 2026** ([record](2026-12-25-STD-ERROR-POLICY.md)): the twins are removed (`Hosted.after` is QOS's and is not), each old name is a compile error that says what to write, and `std/panics.tsv` lists the 96 places where std still stops its caller, held by a check in the push tier. The count above was low: 20 modules called `error`, most of them on a mistake in the program, which the policy keeps. Eight stops on a failure of the world are left and are listed as owed. The accessors already followed D2.

### 2.5 Repository-layout and tooling cruft

- `scripts/` holds only one script (`generate-printer-alert-codes.sol`) plus stale `__pycache__/`, while ~20+ scripts live under `tools/` (which also has stale `__pycache__/`).
- `sol-vm/` mixes the Sol VM (`Sol/`) with general FP-RISC build and package tooling (`Build.hs`, `BuildCache.hs`, `Pkg.hs`, `Project.hs`), while `sol/` holds `lib/`, `examples/`, `scripts/`, `web/`, and `SKILL.md`.
- The repository root carries five `cabal.project*` files (`cabal.project`, `cabal.project.dev`, `cabal.project.freeze`, `cabal.project.local`, `cabal.project.local.example`) and the `fprc` symlink (removed 25 Dec 2026, Pre-1.0 audit N3).

## 3. Phased plan

Work is ordered from lowest risk / highest clarity to broader structural refactors. Each phase is an independent PR (or small PR pair) with its own exit gate.

| Phase | Scope | Rough size | Exit gate |
| --- | --- | --- | --- |
| 1 | Remove dead `--arc` modules (`compiler/Arc*.hs`, `machine/builtin/arc.c`, driver branches in `Target.hs`, `Emit.hs`, `Support.hs`) and fold `Core/Opt/PairReturns.hs` (`productWorkerWidth`) into typed-return/codegen layout. | Small | Full compiler build and test suite green; `--arc` still returns the existing removal error message. |
| 2 | Audit all 22 `FPR_NO_*` switches and 166 `FPR_*` env vars; classify each as *keep (active diagnostic)*, *keep (documented user knob)*, or *remove (settled rollback)*; delete settled switches, their `Options.hs` fields, and cache-key suffixes. | Medium | Documented inventory of remaining `FPR_*` vars; no stale `-no*` cache-key suffixes for removed passes; tests green. |
| 3 | Settle `std/` error-handling policy (panic twins vs. `Result`-only, `Option` vs. `Result` accessors) and migrate or deprecate inconsistent signatures before 1.0 freeze. | Medium | Written policy in `std/` conventions; all 19 panicking modules audited and either aligned or explicitly justified as invariant traps; tests and examples updated. **Built 25 Dec 2026** ([record](2026-12-25-STD-ERROR-POLICY.md)), except eight stops that are listed as owed. |
| 4 | Split `compiler/Effects.hs` into focused submodules under `compiler/Effects/` (e.g., types/syntax, checking/inference, lowering/evidence) with `Effects.hs` as a thin facade. | Medium | No behavioral diff; `cabal build` and effect tests green; no single module over ~1,000 lines. |
| 5 | Decide whether `runtime/*.inc` stays single-TU for inlining/LTO or splits into separate `.c` units with internal headers; split `runtime/fpr.h` into public ABI vs. internal runtime headers if moving to multi-TU. | Medium–Large | Runtime benchmarks show no regression; clean C build on macOS/Linux (arm64 & x64). |
| 6 | Consolidate `scripts/` into `tools/`, add/verify `__pycache__` ignores, clean up unused root `cabal.project*` files, and evaluate whether FP-RISC build/pkg modules (`Build.hs`, `BuildCache.hs`, `Pkg.hs`, `Project.hs`) should move out of `sol-vm/` and whether `codegenRev` can be hash-derived. | Small–Medium | CI and local build instructions updated; no broken script paths. |

## 4. Where it fits relative to the 1.0 freeze

Not all phases are coupled to the 1.0 release criteria:

- **Must settle before the 1.0 API freeze:** **Phase 3 (`std/` error-handling consistency)**. Changing `KvLog`, `Poller`, `Actor`, `TypedActor`, `Hosted`, or accessor return types (`Option` vs. `Result`) is a breaking library change. Once 1.0 ships, removing panic twins or normalizing return types becomes a major-version break.
- **Can land before or after 1.0 (purely internal):** **Phases 1, 2, 4, 5, and 6**. Removing dead `--arc` code (Phase 1) and pruning settled `FPR_NO_*` switches (Phase 2) are cheap to do before 1.0 and reduce surface area to test during the release candidate window, but neither blocks the freeze. Splitting `Effects.hs` (Phase 4), restructuring `runtime/*.inc` (Phase 5), and tidying repo layout / `codegenRev` (Phase 6) can land whenever convenient without affecting user code.

## 5. Open decisions

| # | Decision | Recommendation | Blocks |
| --- | --- | --- | --- |
| D1 | Should `std/` keep panic twins (`put`/`tryPut`, `sendOrDie`/`send`, `callOrDie`/`callSure`) for ergonomics, or standardize on `Result` for all fallible I/O and actor ops? | Standardize on `Result` for I/O and messaging; reserve `error` strictly for programming invariants (e.g. out-of-bounds, violated preconditions) or explicit `!`/unwrap helpers. **Built as recommended on 25 Dec 2026**; the one named exception is the runners (`run`, the live server), because a `main` that answers `Err` exits 0. | Phase 3 (pre-1.0) |
| D2 | For structured lookup accessors, should `Option` (`std/json`, `std/map`) or `Result` (`std/jsondoc`) be the standard when a key is absent vs. wrong type? | Use `Option` for simple key-absence lookups and `Result` when callers need to distinguish missing key from type/parse mismatch, documented explicitly per module. **Surveyed 25 Dec 2026**: std already follows it; four accessors that answer a default say so where they are defined. | Phase 3 (pre-1.0) |
| D3 | Which of the 22 `FPR_NO_*` switches are still needed for active debugging/bisection (like `FPR_NO_LOOP_REGIONS`) vs. safe to delete? | Keep only switches tied to active optimization investigations (e.g. `FPR_NO_LOOP_REGIONS`) and general triage (`FPR_NO_INLINE`, `FPR_NO_RUN_CACHE`, `FPR_NO_BLOCK_CACHE`); remove settled codegen/lowering rollbacks. | Phase 2 |
| D4 | Replace manual `codegenRev = 314` with a build-time hash of compiler/ABI inputs, or keep manual bumping with a CI guard? | Derive the cache rev from a deterministic hash of the compiler binary or ABI-affecting sources if build tooling supports it cleanly; otherwise keep manual `codegenRev` and document the bump rule. | Phase 6 |
| D5 | Split `runtime/runtime.c` and `runtime/actors.c` `.inc` files into separate `.c` translation units, or keep single-TU `.inc` aggregation for cross-unit inlining without LTO? | Measure with LTO (`-flto`) vs. single-TU first; only split into separate `.c` units if benchmarks stay flat, and split `runtime/fpr.h` into public vs. internal headers regardless. | Phase 5 |
| D6 | Move FP-RISC build/package modules (`Build.hs`, `BuildCache.hs`, `Pkg.hs`, `Project.hs`) out of `sol-vm/` into their own package/directory, or leave them where they are until post-1.0? | Defer until post-1.0 unless `sol-vm/` is being decoupled independently; move `scripts/generate-printer-alert-codes.sol` into `tools/` right away. | Phase 6 |

## 6. Method

Inspected against `/Users/jasonqin/Documents/GitHub/fprisc` at `3ece326d`:
- Direct file inspection and line counts across `compiler/`, `runtime/`, `core/`, `std/`, `sol/`, `sol-vm/`, `scripts/`, and `tools/`.
- Symbol and env-var scans for `FPR_*`, `FPR_NO_*`, `--arc` / `tgtArc` / `oArc`, `PairReturns`, `codegenRev`, and `error "` calls across `std/*.fpr`.
- Direct read of `core/builtin.fpr` and `core/prelude.fpr` to confirm layering.

Not probed in this pass:
- Runtime benchmark impact of splitting `.inc` files into separate `.c` translation units (deferred to Phase 5).
- Call-site usage counts across downstream projects (e.g. `qos`, `pcb-planner`, `terra-ii`) for every `std/` panic twin (needed before executing Phase 3). Counted on 25 December 2026: 18 uses in `qos` and one in `logbook`, none anywhere else ([the table](2026-12-25-STD-ERROR-POLICY.md#uses-in-this-repository-and-others)).
- Individual test-suite dependencies on each of the 22 `FPR_NO_*` switches (needed at the start of Phase 2).
