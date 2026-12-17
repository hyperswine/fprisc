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

## Reconciling the 166 names in the intent

The original search counts macro names, fragments and environment
settings together. To reproduce the count at either revision, run
`git grep -hoE 'FPR_[A-Z0-9_]+' HEAD -- compiler runtime | sort -u`
with HEAD set to `3ece326d` or `f1324ae0`. Both have 166 matches.
The only changes to that set are the retirement of FPR_NO_TYPED_REUSE
and the addition of FPR_REGION_PROFILE. The other retired switch,
FPR_NO_TYPED_RETURNS, was assembled at runtime and escaped the scan.

Of the 166 current spellings, 51 are complete Compiler.Options
keys covered above. The remaining 115 are listed below without the FPR_
prefix. Keep the compiler and host settings as user controls, preserve
diagnostics for tracing and test builds, and keep build definitions and
internal symbols out of the optimizer option parser. NO_ is the prefix
used to assemble 36 full switch names. NO_BLOCK_CACHE is a build flag.

| Role | Retained names |
| --- | --- |
| Compiler inputs and policy | HOME, PATH, LAYER_GATE, SAFETY_NO_TRUST, EDITOR_RESOURCE_BUDGET_MS |
| Host and publication settings | HARTS, BLOCK_SPIN_NS, DIAG_STDOUT, RELOAD_JOURNAL |
| Diagnostic and test instrumentation | ADMISSION_TEST, ALLOC_SITES, GROWTRACE, INBOX_PROFILE, INBOX_TEST, NODE_CHECK, SCHED_PROBE, SCHED_PROBE_H, LIST_REWRITE_NOTES |
| Build profiles and ABI | BUILTIN, BUILTIN_RAW, BUILTIN_HEAP_MAX_BYTES, ESP_IDF, NATIVE_ABI, PLANE_ACTORS_ABI, PLANE_MEMORY_ABI, POSIX, POSIX_EMBED, POSIX_MODULE, QOSAPP, QOSAPP_SINGLE, SIMPLE_RISC |
| Memory and layout | BUDDY_HEADER, BUDDY_MIN, CACHELINE, DYNAMIC_RING_MAX, INL_CELL, LAYOUT_RAW_FILTER_BIT, LAYOUT_RAW_FILTER_WORDS, LEGACY_CELLS, MANAGED_PREFIX, MSG_PACK, MSG_SLAB_SZ, NBUCKETS, RAW_PREFIX, RBUF_SZ, REGION_FLOOR, REGION_GROWTH, REGION_SLAB, REGION_SURVIVAL, SHALLOW_RESERVE, SLAB_MIN, SLAB_PAD, SLAB_SZ, STACK_HEADROOM, STACK_SZ |
| Scheduling and messaging | ADAPTIVE_BLOCK_SPIN, BACKLOG_LOCKED, BACKOFF_CAP, BOOT_HARTS, DIRECT_HANDOFF, DIRECT_LOCAL_HANDOFF, FUEL_CELL, FUEL_REGISTER, HART_SLOTS, HART_X28, HOST_IRQ_MAX, INIT_HARTS, IO_SLOTS, LAZY_DYNAMIC_RINGS, LOCAL_HANDOFF, NHARTS, NO_BLOCK_CACHE, ORDERED_BACKLOG, PARK, PARKED_SLEEP, PEND_INLINE, PER_HART, RX_ANY, RX_CHARGE, RX_FROM, RX_FROM_DEAD, RX_INLINE, RX_POLL, RX_RESULT, RX_UNKNOWN, SCHED_DISPATCH, SCHED_EVENT, SCHED_FUEL, SCHED_RETURN, SENDER_CREDITS, SPIN_GAP, STATE_GENERATIONS, TAU, UNIT_TICKS |
| Internal constants, macros and prefixes | ARGSPILL, COST_ADD, CTX_WORDS, FLD, FN, FN_CALL_, FN_CALL_0, FN_CALL_1, FN_CALL_2, FN_CALL_3, FN_CALL_4, FN_CALL_5, FN_CALL_6, FN_CSTACK, H, I32_H, NO_, PROBE_NOW, TLS, VEC_LAYOUT_H, WHY_BYTES |
