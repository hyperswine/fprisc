# A hybrid memory model for Sol (15 December 2026)

**Status** — Proposal. Source baseline `06676db3`. The performance hypotheses
below need measurements. No language changes are required.

## Decision proposed

Give Sol explicit control over the lifetime of temporary storage. Keep general
values on the Haskell heap, use regions for short-lived work and give buffers
that outlive a computation an identifiable owner. Share lifetime analysis with
FP-RISC while letting each runtime choose how to allocate and reclaim storage.

Start with stages 1–5 below. The first experiment is especially small. Sol
already computes the size of each register frame. Measure what happens when
the interpreter uses that size directly.

## What exists today

- [Bytecode](../sol-vm/Sol/Bytecode.hs) records a register high-water mark in
  `fnSlots`. [The interpreter](../sol-vm/Sol/VM.hs) ignores it on entry and
  stores registers in an `IORef (Map Reg Value)`. A register write constructs
  a new map path. Tail calls discard the old frame.
- [VM values](../sol-vm/Sol/Val.hs) include boxed data, partial applications,
  persistent vectors and linear vectors. Numeric columns already use
  `ForeignPtr` storage that native code can borrow. Boxed columns can hold
  arbitrary VM values.
- [Vector execution](../sol-vm/Sol/VM/Vector.hs) sometimes makes the kernel
  output buffer the backing store of the returned vector. Reclaiming every
  kernel allocation on return would invalidate that result.
- [Transaction attempts](../sol-vm/Sol/Main/Tx.hs) already have cleanup and
  retry boundaries. Live actors are cancelled and joined before commit or
  retry. These boundaries give the VM places to release temporary storage.
- FP-RISC has [region placement](2026-12-05-PIPELINE-STEP-5-REGIONS.md) and
  [native region operations](../runtime/regions.inc). The explicit native
  `Sys.arena` copies results out and rejects escaping vectors. Sol needs an
  efficient way to return large numeric results without a mandatory copy.

## Allocation and lifetime rules

| Storage | Examples | Reclamation |
|---|---|---|
| Managed | Closures, ordinary lists, shared records, persistent application state | Host garbage collection after the last reference dies |
| Regional | Conversion buffers, temporary indices, per-worker scratch | Release together when all users of the scope have finished |
| Owned | Returned numeric columns, transferable linear buffers | Transfer ownership or release after the last borrow ends |

A region owns its backing storage. Dropping references to managed objects
only makes them eligible for collection. Report those two effects separately.
Linearity permits some ownership transfers, but a live native pointer or
outstanding device operation still prevents reuse.

| Scope | End of lifetime |
|---|---|
| Process or module | Shutdown or invalidation after the last active user leaves |
| Transaction attempt | Completion of commit or abort cleanup, before another attempt starts |
| Actor | Exit and completion of work borrowing its storage |
| Function | Return or tail call after preserving results and outgoing arguments |
| Loop iteration | Back edge or exit after preserving loop-carried values |
| Compute operation | Completion of all workers and device operations using the buffers |

**Invariant.** No live reference may point into released storage. Prefer
allocating a result directly in its destination. Alternatively transfer an
independently owned allocation, or copy a supported value before closing its
scope. If the lifetime is unknown, keep the value managed or independently
owned from the start. Never transfer a slice while freeing its backing slab.

Treat messages, captured arguments, deferred work, buffered effects, REPL
bindings and callbacks as possible escapes. A delayed Haskell computation
must not retain a borrowed pointer beyond its scope. Keep resource cleanup
for files, processes and other capabilities under the existing protocols.
Releasing memory cannot undo an immediate effect.

### Two examples

**Dataset summary.** A statement reads batches, parses rows, updates a small
accumulator and publishes a report. Keep the accumulator outside the batch
region. Reclaim temporary parsing storage after each batch. If the report
contains a slice of the input, copy that slice or retain its owner through
publication. A conflict discards the failed attempt's scratch before retry.
Using only an attempt-wide arena would retain every batch in a long run.

**Neural network inference.** Consider two matrix products separated by an
activation. Once the activation has consumed the first product and all reads
have completed, compatible storage may be reused for the second product.
Keep the final result independently owned. During training, a backward pass
may still need the first product, in which case the same reuse is invalid.
Include allocation and conversion costs in comparisons of serial, multicore
and Metal execution.

## Shared compiler analysis

Build on the [shared optimization proposal](2026-12-15-SHARED-OPTIMIZATION-INTENT.md).
Have typed Core describe which inputs a result may alias, which arguments
may be retained, and where ownership ends. Carry the relevant facts through
Sol lowering. Recheck them after transformations that change calls, control
flow or captures. Unknown calls conservatively retain their arguments unless
a checked summary says otherwise.

FP-RISC can use these facts for native placement and reuse. Sol can use them
for frame liveness, scratch eligibility and output ownership. The
[Sol SSA path](../sol-vm/Sol/JitSSA.hs) covers numeric kernels. Interpreter
calls and transaction boundaries still need their own lifetime checks.
Allow a diagnostic mode to explain each allocation choice and refusal.

## Delivery and acceptance

| Stage | Change | Evidence required before proceeding |
|---|---|---|
| 1 | Add opt-in allocation and lifetime counters | Reproducible baseline, including overhead with counters disabled |
| 2 | Replace register maps with mutable arrays sized by `fnSlots` | Equivalent results and diagnostics for unwritten registers, zero-slot functions, branches, partial applications, debugging and deep tail calls. Measure allocation per call and peak residency |
| 3 | Add bounded scratch pools for one numeric conversion or filter path | Repeated calls reuse storage. Returned vectors remain valid after reuse. Exercise cancellation, overflow fallback and concurrent workers |
| 4 | Bind scratch ownership to attempts and actors | Forced retries, errors, cancellation and successful commits leave no outstanding borrows. Deferred work and surviving REPL values remain valid |
| 5 | Consume shared escape and ownership summaries in diagnostic mode | Explain eligible and refused sites on real scripts. Test captures, unknown calls, messages, loop-carried state and returned aliases against both backends |
| 6 | Add verified region operations to bytecode where measurements warrant them | Reject invalid lifetimes and unbalanced exits. Compare against managed execution across normal and exceptional paths |
| 7 | Reuse compatible buffers across SSA kernels | Match reference results, prove last use and device completion, and measure end-to-end latency and memory |
| 8 | Evaluate a compact VM heap only if boxed allocation remains a major cost | Compare a prototype with the hybrid implementation and document the maintenance cost before deciding |

For stage 2, clear dead references before reusing a frame. Copy outgoing
arguments before overwriting their sources. Retain the current tail-call
space behaviour. For stages 3–4, cap retained capacity per worker and across
the process. Release oversized allocations after use. A long-lived session
should not permanently retain the largest input it has ever seen.

## Measurement plan

Compare each stage with its immediate predecessor using identical inputs,
build settings and worker counts. Record the revision, hardware, runtime
flags, seeds, backend selected and raw samples. Separate cold startup from
warmed runs. Report median and p95 elapsed time, peak RSS, host allocation
and GC time, native bytes allocated and retained, buffer reuse, bytes copied
out of regions and retry cost. Do not add overlapping memory counters.

Cover short scripts, recursive interpreters, list and JSON processing,
streaming batches, repeated matrix workloads, forced transaction conflicts
and a long-running MVU session. Compare with the existing
[multicore](2026-12-15-SOL-MAP-CORES.md) and
[Metal](2026-12-15-SOL-METAL-MAPS.md) baselines where hardware permits.

Require matching outputs, effects and failure behaviour. Check that repeated
fixed-size work reaches bounded steady-state memory after warmup. Adopt an
optimization only when a measured benefit survives run-to-run noise and
regressions on other workloads have been reviewed.

## Open decisions

- How much scratch should each worker retain under a shared process limit?
- Which lifetime facts survive lowering directly, and which need verification
  against the final bytecode or SSA control flow?
- When is copying a small result cheaper than retaining a large backing store?
- Would an explicit scoped allocation API help users after automatic placement
  has been measured? Keep ordinary scripts annotation-free in the meantime.
