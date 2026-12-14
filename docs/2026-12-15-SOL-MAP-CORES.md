# Multicore Sol maps on Apple Silicon

15 December 2026

Ordinary prelude `List.map`, `map` and `Vector.Lin.map` now share a native
CPU scheduling path on Apple Silicon. No source annotation is needed.
The [scheduler](../sol-vm/Sol/Parallel.hs) uses M4-derived thresholds.
The [Metal selector](2026-12-15-SOL-METAL-MAPS.md) measures the selected
CPU path, so its baseline can be multicore.

## Measured latency

Apple M4, 10 CPU cores. Warm medians in microseconds from the
[Sol benchmark](../tests/bench/parmap/cores.sol). Each mode ran three times.
The [full sweep](../bench/2026-12-15-sol-map-cores.json) includes forced
1, 2, 4 and 10 lanes in rotated order, followed by a separate alternating
run for automatic CPU and automatic CPU plus Metal. These are tuning cases.
Results include dispatch, arithmetic, synchronization and result delivery.
The list timer includes indexing through the last output to force its spine.
Input creation, vector validation and vector disposal are outside the timer.

| Map | Rows | 1 lane | 2 lanes | 4 lanes | 10 lanes | Auto CPU | Auto CPU + Metal |
|---|---:|---:|---:|---:|---:|---:|---:|
| Affine vector | 64 | 5 | 6 | 8 | 14 | 5 | 5 |
| Affine vector | 32,768 | 55 | 38 | 41 | 42 | 40 | 42 |
| Affine vector | 1,048,576 | 1,557 | 819 | 488 | 320 | 317 | 312 |
| Dense vector | 4,096 | 55 | 39 | 46 | 43 | 41 | 43 |
| Dense vector | 1,048,576 | 13,338 | 6,802 | 5,668 | 3,445 | 3,429 | 978 |
| Affine list | 65,536 | 4,437 | 4,658 | 4,469 | 4,511 | 4,571 | 4,573 |
| Dense list | 65,536 | 19,423 | 17,900 | 19,175 | 18,243 | 18,106 | 18,634 |

The 64-row affine vector gives an end-to-end overhead estimate of 1, 3 and
9 µs above serial for 2, 4 and 10 lanes. This varies with worker availability
and excludes cold startup. Lanes are logical slices. Grand Central Dispatch
controls physical scheduling. List packing and reconstruction stay serial.
List gains are small and noisy. Repeated bulk work benefits from retaining
a vector. Combined mode can lose time probing Metal near crossover.

## Policy and invariants

The native JIT must already have accepted a scalar-output numeric map.
Require a single straight-line callback with one fuel tick, no helper calls,
up to 512 body instructions and at most 32 input columns. This excludes
arbitrary callbacks, reductions and record outputs. The explicit standard
library parMap and parMapReduce paths retain their existing chunk semantics.

* CPU work is rows times (12 plus weighted arithmetic). Integer multiplication
  costs 2, division costs 8 and other supported binary arithmetic costs 1.
* Keep fewer than 4,096 rows or 320,000 work units serial. Lists also need
  at least 16,384 rows and arithmetic weight 80.
* Select two lanes below 600,000 units, four for lighter arithmetic below
  1,200,000 units, and up to ten otherwise. Honor the runtime core budget.
* Reuse the existing nonblocking parallel lease across actors and nested
  calls. A busy lease takes the serial path. Cross-ISA captures stay serial.
* The synchronous native driver borrows input pointers, offsets all numeric
  columns, shares immutable captures and assigns disjoint output ranges.
  Private fuel must match each slice length. Any mismatch replays serially
  with untouched caller fuel to preserve arithmetic errors and overflow retry.

## Reproduction

Run the following from the FP-RISC root. Each line of benchmark output
contains map name, rows, repetition, elapsed 100 ns ticks and final value.
Use vector repetitions 7–21 and list repetitions 3–11. Repeat three times,
rotating invocation order. Enable SOL_PAR_TRACE=1 and SOL_METAL_TRACE=1
in separate diagnostic runs. An explicit RTS -N1 prevents native CPU fan-out.

```sh
make fpr
export FPR_HOME="$PWD"
./fpr sol tests/sol-checks/map-cores.sol
for lanes in 1 2 4 10 auto
do
  SOL_JIT_STATS=1 SOL_METAL_MAP=cpu SOL_MAP_CORES="$lanes" ./fpr sol tests/bench/parmap/cores.sol
done
SOL_JIT_STATS=1 SOL_METAL_MAP=auto SOL_MAP_CORES=auto ./fpr sol tests/bench/parmap/cores.sol
```
