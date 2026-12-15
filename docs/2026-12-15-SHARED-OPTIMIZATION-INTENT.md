# Shared optimization analyses for FP-RISC (15 December 2026)

**Status** — Intent. The baseline is the local source at `abef2dc1`. The stages
below describe planned work. No performance improvements are claimed here.

## Intent

Give the compiler a shared way to establish which values escape, which fields
callers need and which computations may move or run concurrently. Use those
facts first to eliminate allocations across helper calls, then to extend
fusion, code motion and automatic parallel execution. Keep ordinary FP-RISC
source and its observable behaviour unchanged.

For example, a helper that reads a unit's position may return a reference to
that position without retaining the enclosing unit. A caller could then reuse
the unit's outer record while keeping the position alive. If another caller
only reads one coordinate, it may be possible to pass that coordinate directly.
These are separate questions about aliases, ownership and demand. Each
optimization should be able to ask just the questions it needs.

## Starting point

The [native pipeline](../compiler/Compiler/Native/Core.hs) already runs typed
passes for [field workers](../compiler/Core/Typed/FieldWorkers.hs),
[product returns](../compiler/Core/Typed/ProductReturns.hs),
[constructor reuse](../compiler/Core/Typed/Reuse.hs),
[owned lists](../compiler/Core/Typed/OwnedLists.hs),
[owned maps](../compiler/Core/Typed/OwnedMaps.hs) and
[list fusion](../compiler/Core/Typed/ListFusion.hs). Several passes independently
inspect how values are passed, captured, read or consumed. The
[SSA loop optimizer](../compiler/Codegen/LoopOptimize.hs) already moves a
conservative set of invariant operations. Compiled FP-RISC has explicit
[list](../std/list.fpr) and [vector](../std/vector.fpr) parallel operations.
Sol has measured [multicore](2026-12-15-SOL-MAP-CORES.md) and
[Metal](2026-12-15-SOL-METAL-MAPS.md) scheduling policies on Apple Silicon.

## Implementation order

Start with stages 1–3 as one allocation-focused milestone. Establish the facts
before broadening the transformations that consume them.

1. **Escape and alias analysis.** Compute summaries across direct calls and
   recursive groups. Distinguish temporary reads, returned aliases, retained
   fields, closure captures and actor transfers. Track where a closure goes
   separately from what it captures. Start with known callees and treat
   unresolved calls conservatively.
2. **Field demand.** Propagate the fields a caller observes backwards through
   projections, pattern matches, helpers and branches. Distinguish eliminating
   a container from skipping evaluation of its contents. Preserve strict
   evaluation order, effects, traps and divergence.
3. **Worker/wrapper transformations and ownership-driven updates.** Use both
   analyses in existing argument and return workers, then in consuming workers
   and collection reuse. Try passing only demanded fields through helpers and
   reusing nested products when the old value has no remaining observers.
   Retain layout, linearity and pool lifetime checks. Account for register
   pressure and code growth when choosing a worker.
4. **Effect-aware code motion.** Carry evidence about effects, dependencies,
   termination and possible traps into SSA. Start with invariant helper calls
   in loops. A pure call may still fail or diverge. Check zero-trip loops,
   conditional execution, mutable reads and safepoints before moving work.
5. **Cross-function fusion.** Extend existing producer and consumer recognition
   through helper boundaries. Start with a wrapped map/filter/fold chain, then
   investigate user-defined producers and shared traversals. Preserve callback
   order wherever observable and avoid duplicating expensive producers.
6. **Automatic map scheduling.** For eligible ordinary FP-RISC maps, compare
   sequential, SIMD and multicore execution. Evaluate GPU execution where a
   supported kernel exists. Measure dispatch, transfer and synchronization on
   each target. Use Sol's measurements as a starting hypothesis. Keep a serial
   path for small workloads, unavailable backends and uncertain safety.
7. **Independent computations.** Explore concurrent evaluation of independent
   calls and bounded recursive tasks. Require safe captures, compatible effects,
   sufficient work and a defined ordering for failures. Bound nested parallelism
   and retain predictable execution on resource-constrained profiles.

## Evidence and acceptance

Key summaries by checked function and binder identities. Recompute or invalidate
affected facts after a rewrite, including dependent callers. Keep legality
separate from profitability. Record why a transformation was accepted or
declined in the compiler's per-function trace.

The first milestone should demonstrate a helper call where a temporary record
disappears or its storage is reused, alongside a near-identical case where a
retained alias prevents unsafe reuse. Inspect generated code and count
allocations. Include recursive calls, closure captures and an unused field
whose evaluation traps. Retire duplicated checks only after comparing decisions
and explaining disagreements.

For each stage, compare against the preceding implementation with identical
inputs, targets and build settings. Check results, observable events and first
failure. Record compile time, emitted size, allocation counts, peak live memory
and elapsed time where measurable. Use focused regressions first, then QOS
workloads and fixed-seed Terra II simulations. For scheduling, report the
workload sizes where each backend wins end to end, including cold and warm runs.

## Open decisions

- How deep should field paths and recursive summaries go before falling back
  to an unknown result? Which summaries should survive separate compilation?
- Which facts can Sol share with FP-RISC, and which must each frontend prove
  independently before lowering to SSA?
- When should the compiler prefer an existing worker over generating another
  variant, especially on small targets?
- Which profiles should permit automatic parallel execution by default?
  How should they handle nested work, deterministic failures and timing bounds?
