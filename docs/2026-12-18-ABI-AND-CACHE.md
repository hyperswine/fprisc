# Pre-1.0 ABI and compiler options, 18 December 2026

This updates phases 1 and 2 of the [cleanup intent](2026-12-17-INTERNALS-AND-API-CLEANUP-INTENT.md).
See the [migration notes](2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md) for source changes.
Rebuild native modules and the matching QOS host with codegen revision 318.
The new conversion return values affect the call ABI. The revision still
guards published artifacts and external hosts independently of local caches.

## What remains live

Only the explicit `--arc` spelling is retired. CommandLine records it only
for the rejection diagnostic. The driver derives ABI selection from the
arguments on demand, eliminating the duplicate oArc state.

| Input | Required implementation |
| --- | --- |
| Neither option | Standard profile rules |
| `--raw` | Representation checks and raw lowering without retain/release |
| `--heap-budget` on a managed library | Ownership instrumentation, runtime adapters and heap admission |

Arc.lowerUnitWithEntries and Arc.Products/Uniform implement those last two
rows. machine/builtin/arc.c is part of the hashed static arena contract.
Removing those files would break supported RV64 builds. Exercise both
paths with arc-removal.sol and heap-evidence.sol under tests/sol-checks.
The old PairReturns module is gone. The private register-result naming
contract now lives beside twinKey in Core.Typed.ProductReturns.

## Compiler control inventory

The parser in Compiler.Options constructs many names dynamically. A grep
for literal environment keys misses those and includes unrelated C macros.
The following groups cover the optimization and driver surface. Names in
the table take the FPR_NO_ prefix and disable the pass when set to 1.

| Retained for differential testing | Suffixes |
| --- | --- |
| Native instruction and frame selection | X64_RA, X64_SPLIT, SHALLOW_STACK, INDEXED_MEMORY, F64_INLINE |
| Vector, string and list lowering | VEC_SIMD, VEC_FUSE, LIST_FUSE, VEC_PEEK, VEC_FAST, STR_FAST, KEYED_LIST_FOLD, SNOC_FOLD, OWNED_MAP_FOLD |
| Calls, specialization and representation | INLINE, PIPELINE_INLINE, SPEC, KNOWN_CALLS, TYPE_SPEC, TYPED_CASE, CASE_KNOWN, PAIR_RETURNS, FIELD_WORKERS, LOCAL_PRODUCTS |
| Allocation and region diagnosis | LOOP_REGIONS, CALL_REGIONS, PERSISTENT_COPY_OUT, REUSE, BUMP_ALLOC |
| Range analysis, scheduling and rewrites | ASSUME, INTERVAL, TRMC, RECEIVE_TURNS, TICK_BATCH, TICK_WEIGHT, MAP_LOOKUPS |

Retired TYPED_RETURNS and TYPED_REUSE. The old erased alternatives are
gone. Use PAIR_RETURNS or REUSE to disable the whole corresponding
optimization. SCALAR_WORKERS was already ignored and has been removed
from the differential harness. FPR_NO_BLOCK_CACHE is a C build definition.
FPR_NO_RUN_CACHE bypasses the executable cache without changing code.

Other retained settings, with FPR_ implied except where shown explicitly:

- Code generation uses COMPACT_CELLS, SHARED_MAP, PERSISTENT_LOOP and
  ASSUME_CHECK. TYPED_IR_BACKEND validates the selected backend.
- Native tuning uses TYPED_IR_ followed by SELF_LOOPS, EARLY_LOOPS,
  FORWARD_PARAMS, SHALLOW_STACK, ENTRY_ARGS, SPLIT_ENTRY, SHRINK_WRAP,
  FP_POOL, LINK_PAIRS, LOOP_MOTION, STRING_SCAN or FRAMELESS_ENTRY.
- Diagnostic outputs use TYPED_IR, RECEIVE_NOTES, PRECOND_NOTES,
  UNSAFE_SUGGEST, DUMP_CORE, TIMINGS, FPRC_APPLY and FPRC_NATIVE_INSNS.
- Build inputs and instrumentation use CC, FOREIGN, COST_PROBE,
  LAYOUT_CHECK, LAYOUT_FAULT, LAYOUT_REPORT, BUMP_CHECK and REGION_PROFILE.

## Cache contract

Unit compilation and executable builds now share codegenOptionFlags.
The target supplies FP register availability. Executable identity v2
conservatively includes the FP setting. The driver passes one CodegenOptions
value to the target, so native tuning and its cache key agree.
The four previously missing rewrite controls are OWNED_MAP_FOLD,
KEYED_LIST_FOLD, SNOC_FOLD and SHARED_MAP. Ordinary diagnostics still
leave generated-code identity unchanged.

When adding a switch, extend the parser, shared renderer and
tests/CompilerOptions.hs together. Compare default and disabled builds
using tests/sol-checks/config-differential.sol. The latter isolates
caches to compare behavior while the Haskell suite checks key differences.
