# Sol ML: a threaded AVX2 matrix product for the portable CPU path

On 25 December 2026 the portable `host_mm` loop in
[solml.c](../compiler/cbits/solml.c) gained a cache-tiled AVX2 kernel and
row threads. On a Ryzen 5 3600 a single product is up to **23.9 times
faster** and a full CPU `M.trainAdam` fit **4.4 to 8.6 times faster**, with
bit-identical results. Apple hosts still call Accelerate and are unchanged.

This carries out the first two portable CPU steps proposed in the
[NVIDIA and PyTorch comparison](2026-12-25-SOL-ML-NVIDIA-RUNPOD.md).

## Contract

Every kernel and thread count returns the bits of the previous loop. Each
output cell starts at zero and gains `a[i,p] * b[p,j]` for p ascending, as a
separately rounded multiply and add.

- The AVX2 kernel is compiled without FMA, so no product is fused.
- It handles four rows of B per pass and keeps the four adds in p order.
- Threads own disjoint output rows, so the count cannot change a result.
- B is visited in tiles of rows of at most 128 KiB so a tile stays in the L2
  cache while every output row of a thread uses it. Tiles ascend in p.

`tests/sol-checks/ml.sol` now hashes a 97 × 509 × 523 product under the plain
kernel with one thread, AVX2 with one thread and AVX2 with three threads,
and requires equal digests. The digest also equals the 0.24.0 build's. The
24-step benchmark fits return the same parameter bytes as 0.24.0 for all
three networks (SHA-256 of the `verify` dump).

## Selection

| Setting | Effect |
|---|---|
| unset | AVX2 when the CPU reports it, otherwise the plain kernel. Threads as below. |
| `SOL_ML_THREADS=n` | Use at most n threads, 1 to 64. |
| `SOL_ML_KERNEL=plain` | Use the plain kernel. For tests and comparison. |

The default thread limit is the number of CPUs the process may run on,
capped at 8. A product uses one thread per 8,388,608 multiply-adds, and one
thread below twice that, so each thread has about a third of a millisecond
of work to repay its start. Threads are created per call. Twelve threads beat eight
only on the largest product measured.

The plain kernel is the fallback for x86-64 CPUs without AVX2 and for every
other architecture. It gains tiling and threads only. It has run only on
x86-64. Linux arm64 compiles this path and was not built or tested here.

## Results

Ryzen 5 3600, Ubuntu 22.04.5 under WSL 2, source build of `v0.24.0` with
only `solml.c` replaced.

Single products, best of five, in milliseconds
([all shapes](../bench/2026-12-25-sol-mm-kernel.txt)):

| m × k × n | 0.24.0 loop | AVX2, 1 thread | AVX2, default threads | Speedup |
|---|---:|---:|---:|---:|
| 256 × 128 × 256 | 2.844 | 0.325 | 0.325 | 8.7× |
| 256 × 512 × 128 | 6.221 | 0.647 | 0.357 | 17.4× |
| 256 × 512 × 1,024 | 44.195 | 4.415 | 1.909 | 23.2× |
| 256 × 1,024 × 256 | 24.112 | 2.693 | 1.079 | 22.3× |
| 512 × 256 × 1,024 | 46.673 | 6.534 | 2.120 | 22.0× |
| 129 × 1,027 × 515 | 23.252 | 2.259 | 0.974 | 23.9× |

The smallest product stays on one thread by the rule above. The plain
kernel with one thread matched the old loop's time within 6%.

24-step full-batch Adam fits on the CPU path, median milliseconds excluding
trial 0 ([samples](../bench/2026-12-25-sol-cpu-mm.csv)):

| Network | 0.24.0 | New, 1 thread | New, default | Speedup | PyTorch 2.11 CPU | Sol GLES, RX 7600 |
|---|---:|---:|---:|---:|---:|---:|
| 128 → 256 → 64 | 294.3 | 68.2 | 66.9 | 4.4× | 27.3–27.8 | 20.5 |
| 256 → 512 → 128 | 1,197.8 | 252.4 | 215.2 | 5.6× | 49.1–51.9 | 50.7 |
| 512 → 1,024 → 256 | 4,682.4 | 772.8 | 546.2 | 8.6× | 151.6–154.2 | 219.8 |

PyTorch's lead on this machine falls from 11–31 times to 2.4–4.4 times.
The GLES path remains 2.5 to 4.2 times faster than the CPU path.

## What limits the fit now

The fit speeds up less than the product because the reference training loop
in [ml.sol](../sol/lib/ml.sol) does more than multiply. With tracing on, the
72 standalone products of one fit took about 104 ms of a 629 ms fit of the
largest network. The rest is the two forward `dense` calls per step, a
transpose of the output weights per step, and about a dozen whole-tensor
element-wise passes per Adam update, each allocating a new tensor. These
were not profiled separately.

Next steps, in likely order of value:

1. Profile one fit to split the remaining time between forward products,
   transposes, element-wise passes and allocation.
2. Add a fused Adam update in C, one pass over weights, gradient and both
   moments, in place of the chain of `scale`, `add`, `mul`, `sqrtCells` and
   `divide`.
3. Take the operation switch out of the `sol_ml_unary` and `sol_ml_binary`
   loops so each case is a plain loop the compiler can vectorize.
4. Give `matmul` transposed-operand forms so `transpose lw` is not
   materialized every step.
5. Keep a thread pool if profiling shows thread starts matter for products
   between 16 and 64 million multiply-adds.

## Reproduce

```sh
make fpr
export FPR_HOME="$PWD"
./fpr sol tests/sol-checks/ml.sol
gcc -O2 -Icompiler/cbits bench/sol-mm-kernel.c -lEGL -lGLESv2 -lm -lpthread -o mm
SOL_ML_BACKEND=cpu ./mm 5
SOL_ML_BACKEND=cpu SOL_ML_THREADS=1 ./mm 5
for t in "" 1; do
  SOL_ML_THREADS=$t SOL_ML_BACKEND=cpu ./fpr sol bench/sol-train-adam.sol
done
SOL_ML_BACKEND=cpu ./fpr sol bench/sol-train-adam.sol verify | grep PARAMS | sha256sum
```

Drop the two GL libraries from the harness link line on a host whose build
has no GLES headers. The `verify` digest on x86-64 is `c1ea80d6…ed02bb`
before and after.
