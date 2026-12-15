# Runtime bounds, turns and numerical work

15 December 2026. Local validation on Apple M4.

## Runtime and verification

The [bounds register](2026-09-19-BOUNDS.md#deferred-written-down-to-be-addressed-another-time)
covers startup allocation, rendering, ring policy and linker options.
After `make fpr`, run `./fpr sol tests/runtime-bounds/check.sol`. This checks
an oversized nested tuple through str, print and interpolation, sends and
receives 1,048,577 ordered messages and exercises boot sizing and explicit
single-hart sizing. Both GNU ld and LLD checked the default stack sizes,
overrides and a misaligned override here. The four-hart deadmail case
reported less than 16 MiB across 900 more deaths.

[MVU](2026-12-15-MVU-CODATA.md) separates a guarded producer from the
structurally decreasing drain. The checker runs both checks before
lifting handler lambdas. The pacing decision is finite. Clock progress,
the number of incoming messages and application callbacks still need
external contracts for any elapsed-time claim. The standard-library
gate passed 73 of 84 modules, with 11 expected failures. It also caught a
non-tail recursive transaction backoff. The accumulator version passed
the existing txnretry test, including the cap at retry seven.

## Sol tensors

From a script in sol/examples, use the following interface.

```sol
lib = use "../lib/tensor".
T = lib.T.
> m = T.fromList [2,3] [1,2,3,4,5,6];
  bias = T.fromList [3] [10,20,30];
  print (T.toList (T.sum 1 (T.add m bias))).
```

This yields [66,75]. Tensor owns one linear Vector. Shape returns the
dimensions and the owner. All other operations consume their tensor
arguments. Rank zero denotes a scalar. Transpose swaps two axes without
moving data. Reshape preserves logical order, materialising a strided
view if necessary. Binary operations align trailing axes and use stride
zero for a broadcast dimension. Reduce takes a zero-based axis, a left
fold function, an initial value and the tensor. An empty axis produces
the initial value for each output. Add, mul and sum have explicit F64
variants (addF64, mulF64, sumF64).

Map routes through Vector.Lin.map and its existing dispatch policy.
Matmul broadcasts the batch axes, gathers each matrix and uses the
existing native mmul operation. Gathering, broadcasting and reduction
are scalar Sol loops. No GPU speedup is claimed. Run the following
from the checkout for both values and shape-error tests.

```sh
SOL_JIT=0 ./fpr sol tests/sol-checks/tensor.sol
SOL_JIT=1 ./fpr sol tests/sol-checks/tensor.sol
```

## Counted fuel experiment

The opt-in native helper fpr_fuel_chunk in runtime/fpr.h assumes a
nonnegative starting balance F, a positive weight W, a maximum strip
length L in 1..128, and R complete iterations remaining. Each iteration
would charge W immediately before its work.

* R = 0 returns zero and leaves the balance alone.
* F <= W charges one step and reaches the ordinary scheduler boundary
  before its work. After resumption the caller executes exactly one step.
* F > W permits min(R, L, floor((F-1)/W)) steps. Every scalar prefix
  leaves positive fuel. No yield can occur inside it. Both executions
  reach the next boundary with the same balance and completed work.
  The product fits because it is bounded by F-1.

By induction the scheduler sees the same sequence of completed prefixes.
This requires a total kernel with no observations of fuel, nested ticks,
callbacks, early exits, traps or shared effects. No compiler pass applies
it to arbitrary loops. A new kernel needs its own maximum instruction
gap qualification before use in a latency-bound profile.

Run `./fpr sol tests/fuel-chunks/check.sol`. On one hart, two competing
actors matched across 84 pairs for order digest, switches, values, final
balances and preemption counts. The observer runs only during trace
checks. Timings cover both actors from first kernel start to last finish,
ten million steps each, alternating order, one warm-up and eleven timed
pairs. These microbenchmarks exclude process startup.

| Weight | Ordinary median | 32-step median | Speedup |
|---|---:|---:|---:|
| 1 | 30.802 ms | 27.523 ms | 1.12× |
| 17 | 30.933 ms | 27.479 ms | 1.13× |

## QOS

The sibling QOS checkout contains tests/turn-admission/run.sol and
docs/2026-12-15-TURN-ADMISSION.md. The exact linked RV32 fixed-slot
image has a model bound. Portable runs the same application update
through its own actor services. The two images have different runtime
contracts and do not share cycle bounds.
