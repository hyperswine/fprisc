# Sol integer maps on Apple Silicon

15 December 2026

Sol can run a pure scalar `Vector.Lin.map` on Metal when repeated calls justify
the cost. The CPU baseline is the native shared SSA JIT. Both fill a fresh
VM column directly, eliminating an intermediate Haskell list for integer maps.

## Contract

[Sol.Metal](../sol-vm/Sol/Metal.hs) lowers the verified SSA scalar function
registered by [HandJIT](../sol-vm/Sol/HandJIT.hs). The first supported subset
is one Int column, up to 32 Int captures, one block, one fuel tick per row
and up to 512 body instructions. Constants, column loads, addition,
subtraction, multiplication and floor division are supported. Calls, branches,
floating point, record inputs and reductions remain on their existing paths.
No implicit F64 to F32 conversion occurs.

The Metal kernel uses checked signed 32-bit values in 64-bit storage.
Addition, subtraction and multiplication widen before checking. Division
corrects truncation toward zero to floor and guards zero and minimum Int32
divided by negative one. Wide constants decline lowering. Out-of-range data,
captures or intermediate results invalidate the whole dispatch. Only successful
results are copied out and charged fuel. On failure the native JIT runs on
the original input and retains its normal overflow and interpreter behavior.

The [Metal bridge](../compiler/cbits/solmetal.m) caches pipelines by source
with a target limit of 64. Captures are runtime arguments. Automatic mode
queues compilation in the background with at most eight pending sources.
Only source strings escape the call. One synchronized shared scratch buffer
grows to the largest request and stays allocated for reuse. A separate fault
flag protects delivery. Concurrent Metal maps serialize. The two host copies
and completion wait are included in the measured device path.

## Selection and calibration

Work weights are 1 for add/subtract, 2 for multiply and 8 for division.
With n rows, w weighted operations and b = 16 bytes read and written per row,
the starting estimates in nanoseconds are

    CPU = n * (1 + 0.12*w + b/40)
    GPU = 180000 + n * (b/40 + b/100 + 0.002*w)

Automatic mode starts with three native calls per kernel and power-of-two
size bucket. It requires at least 4,096 rows, estimated CPU time of 300 µs
or more and a predicted GPU time below 95% of CPU time to probe. During
compilation the CPU continues serving calls. After three successful GPU
samples the threshold becomes 75%. Each backend uses the median of its last
seven observed times divided by the corresponding estimates. Samples are
local to the prepared program on the current machine and reset on restart.
A range failure defers retries for 16 CPU calls and unavailability for 1,024.
The model can miss wins near crossover or after load changes because only
the selected path is measured. Short programs can finish before GPU use.

## M4 results

[Per-case measurements and totals](../bench/2026-12-15-sol-metal-map.json)
come from the [Sol sweep](../tests/bench/parmap/metal-map.sol) on Apple M4
arm64. The holdout changes vector sizes and keeps the same four kernels.

| Sweep | Calls per run | SSA JIT | Forced Metal | Auto | Auto speedup over SSA | Faster backend selected |
|---|---:|---:|---:|---:|---:|---:|
| Original | 700 | 1125.95 ms | 282.04 ms | 372.61 ms | 3.02× | 25/28 |
| Held-out sizes | 600 | 832.53 ms | 238.40 ms | 304.70 ms | 2.73× | 22/24 |

Totals are median sums of completed map times over three fresh processes
per mode with rotated ordering. They include first calls, calibration,
output allocation and delivery, excluding input creation, validation, freeing
and program startup. System shader caches were left intact. Large calls
dominate these totals. Forced Metal wins overall but loses badly on small
maps. For example, warm affine at 4,096 rows took 11 µs native, 150 µs
forced Metal and 14 µs auto. At 65,536 rows the dense kernel took 797 µs,
229 µs and 232 µs respectively.

For each case compare pooled median times for calls 11–25 against a separate
traced run's majority decision over those calls. All five misses favored CPU.
The largest held-out miss was affine at 393,216 rows (574 µs CPU vs 384 µs
Metal). Tracing can change timing. The separate forced traces confirmed all
1,300 maps ran on device. Each timed call checks the last row with a changing
capture. The regression fixture compares every row against a scalar reference.

## Reproduce

Run from the repository root after building fpr. Repeat with the final
argument omitted for the original sweep. Rotate cpu, metal and auto across
runs. Use SOL_METAL_TRACE=1 separately to see decisions and retries.

```sh
make fpr
export FPR_HOME="$PWD"
./fpr sol tests/sol-checks/metal-map.sol
for mode in cpu metal auto
do
  SOL_MAP_CORES=1 SOL_JIT=1 SOL_GPU=1 SOL_JIT_STATS=1 SOL_METAL_MAP="$mode" ./fpr sol tests/bench/parmap/metal-map.sol holdout
done
```

The output fields are kernel, row count, trial, elapsed 100 ns ticks and
last result. SOL_METAL_MAP defaults to auto on Apple Silicon. Forced metal
still honors eligibility and fallback. SOL_GPU=0 disables GPU execution.
SOL_JIT=0 bypasses this SSA map path. SOL_HJIT_XCHECK keeps native execution
for cross-architecture captures. Other platforms retain CPU integer maps.
