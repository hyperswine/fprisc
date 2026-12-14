# Sol stack JIT retirement

14 December 2026 · working tree based on `14fde14a`

Sol now has one native compilation path. `Sol.JitSSA` lowers kernels into
`Codegen.IR`, then the shared verifier and simplifier run before
`Codegen.SolJit` emits ARM64 or x86-64 instructions. The old stack IR,
both stack assemblers and the `SOL_JIT_SSA` switch have been removed.
`SOL_JIT=0` still forces bytecode execution.

The prepared script cache (schema 12) retains checked scalar parameter and
result types. Scripts, eval and REPL commands pass this evidence to kernel
lowering. An arity or known scalar type disagreement declines the kernel
before installation. Set `SOL_JIT_DEBUG=1` to see the checked binder count
and decline reasons. A new prepared program gets fresh native address
caches so a prior definition cannot bypass the check. Retries of one
program share its caches.

Kernel inference remains necessary for polymorphic positions, record
layouts and programs compiled without typed evidence. The cross-check
covers known scalar positions, captures and reachable helper variants.
It does not establish field-by-field agreement for an aggregate.

## Execution evidence

The x86-64 floor division encoder now derives branch lengths from the
instruction sequences it skips. Checked and constant-divisor cases share
the same correction for opposite signs. The register spill test also
exposed a crash on x86-64. Frame-relative spill slots now start below
all saved registers.

On an Apple M4 the ARM64 results and final fuel matched x86-64 execution
under Rosetta for 31 calls. These included 10 direct kernels, 12 calls
from cold and warm runs of the signed division fixture, and 9 from
the JIT and Collatz examples. The fixture produced 40000, 19518 and
−40200 with both the interpreter and JIT. The direct cases cover
spills, signed boundaries, division by zero, overflow, traps, vector
maps, filters, floating-point folds and record output.

The `sol-native` workflow runs the reverse comparison on Linux using
QEMU for ARM64. To reproduce locally, set `SOL_HJIT_XCHECK` to an empty
directory when running `cabal test SharedJitIR`. Compile `tools/hjrun.c`
for the other ISA and pass each matching blob and case to that executable.
The runner accepts earlier dumps without fuel counters.

The focused Cabal suites SharedJitIR, CorePipeline, TypedCore,
SolReplIncremental and SolSerial passed. Sol lowering matched on all
28 fixtures and caught all three negative controls. Native conformance
passed 122/122. Sol passed 92/122 with exactly the 30 recorded exceptions.

The separate native pipeline corpus matched 21 of 23 expected results.
The pre-change executable reproduced both exceptions. The helpers benchmark
printed 1239996717 instead of 1259995281. The fusion overflow fixture
printed 12000000000000000000 and exited successfully where the fixture
expects an overflow. Both expectations remain unchanged.

## Performance

Each workload ran in a fresh process with a warm script cache, GPU off
and JIT counters enabled. After one warmup per mode, the two binaries
alternated order for 30 pairs. The baseline used the stack backend at
`14fde14a`. The SSA binary preceded the final change to record fuel in
replay dumps. Other tests were running concurrently, so small wall-time
differences should be treated as noise. See the [recorded medians](../bench/2026-12-14-sol-jit-retirement.json).

| Example | Stack elapsed ms | SSA elapsed ms | Stack kernel ms | SSA kernel ms |
| --- | ---: | ---: | ---: | ---: |
| jit | 47.853 | 45.975 | 7.65 | 3.372 |
| bench | 389.813 | 283.631 | 205.326 | 94.564 |
| physics | 1648.549 | 1578.667 | 0.032 | 0.021 |
| mlpipe | 2976.748 | 1679.449 | 1443.249 | 103.801 |

The SSA compiler spent an extra 0.8–2.6 ms compiling kernels per process.
The largest gains were in Collatz and ML execution. Physics still declined
the integration kernel and ran just two native folds. No workload changed
its median number of native calls or declines.

All four workloads produced matching results under the interpreter,
stack JIT and shared SSA JIT. For the otherwise silent jit and bench
examples, separate copies printed the computed values. The 100,000-input
Collatz sum was 10753840 in all three modes.
