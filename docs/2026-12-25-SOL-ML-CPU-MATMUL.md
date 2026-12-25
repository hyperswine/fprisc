# Sol ML: a threaded AVX2 matrix product for the portable CPU path

On 25 December 2026 the portable `host_mm` loop in
[solml.c](../compiler/cbits/solml.c) gained a cache-tiled AVX2 kernel and
row threads. On a Ryzen 5 3600 a single product is up to **23.9 times
faster**. With a fused Adam update and cheaper transposes added the same
day, a full CPU `M.trainAdam` fit is **6.1 to 15.5 times faster**, with
bit-identical results. Apple hosts still call Accelerate for products.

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

## The rest of the training step

After the product change, the 72 standalone products of one fit took about
104 ms of a 629 ms fit of the largest network. A second change the same day
cut the remainder. Trained parameters keep the same bytes.

| Change | Effect at the largest network, per call |
|---|---|
| `Packed.adam`: one pass for weights and both moments, replacing 14 packed passes | 1.14 ms for 524,288 cells |
| Transpose in 8 by 8 blocks | 1,024 × 256: 1.79 ms to 0.10 ms |
| ReLU backward without a branch | 262,144 cells: 1.04 ms to 0.03 ms |
| `M.transposeMatmul`, `M.matmulTranspose` | no transposed tensor returned to Sol |
| `M.columnSums` sums columns directly | 0.04 ms, no transpose |
| `sol_ml_unary`, `sol_ml_binary`, bias and activation: one loop per operation | simple cases vectorize |

The unblocked transpose was slow because rows a power of two apart share a
cache set. The old ReLU backward mispredicted on every sign change.

`transposeMatmul a b` is aᵀb. On the portable CPU path the kernel reads `a`
in place. `matmulTranspose a b` is abᵀ. It still copies `b` inside C, because
the kernel needs each row of the right operand contiguous to keep the order
of additions. Both give the bits of `matmul` on the copied transpose, and
`ml-mm.sol` checks that. When a device may take the product, both copy and
call the ordinary product.

`Packed.adam` rounds every multiply and add separately, as the chain did. A
C harness compared it with the chain cell for cell: identical with GCC 11 on
x86-64 at `-O2`, `-O3` and `-O3 -march=native`, and with Apple clang on
arm64. The same harness found the transposed products and column sums
identical on both. The macOS `fpr` itself was not rebuilt or run.

24-step fits, median milliseconds, same machine and method as above:

| Network | 0.24.0 | Product only | All changes, 1 thread | All changes | Total speedup | PyTorch 2.11 CPU |
|---|---:|---:|---:|---:|---:|---:|
| 128 → 256 → 64 | 294.3 | 66.9 | 48.2 | 47.9 | 6.1× | 27.3–27.8 |
| 256 → 512 → 128 | 1,197.8 | 215.2 | 192.7 | 155.9 | 7.7× | 49.1–51.9 |
| 512 → 1,024 → 256 | 4,682.4 | 546.2 | 532.1 | 302.8 | 15.5× | 151.6–154.2 |

PyTorch's lead is now 1.7 to 3.1 times. The largest network is 1.4 times
slower on the CPU than on the RX 7600 through GLES, and the smallest two
remain 2.3 and 3.1 times slower.

## What limits the fit now

One step of the largest network takes 12.6 ms inside a fit. Its packed calls
take 8.2 ms when timed alone with
[sol-train-step.c](../bench/sol-train-step.c):

| Part | ms |
|---|---:|
| Five products, including bias and activation | 6.4 |
| Two Adam updates of weights | 1.7 |
| Everything else | 0.1 |

The other 4.4 ms is outside the C calls and is not attributed. It grows
with the bytes a step allocates, about 16 MiB at this size, and each packed
call returns a fresh buffer. Six GHC runtime settings for nursery size,
heap size and memory return left the largest network within run-to-run
spread. A 32 MiB nursery took the smallest from about 51 ms to about 43 ms
in that session.

For the tanh network the hidden activation alone is about 1.7 ms of a
6.5 ms step: `tanhf` runs one cell at a time on one thread.

Next steps, in likely order of value:

1. Find the 4.4 ms. Time each packed call from inside `fpr` under
   `SOL_ML_TRACE`, then count page faults and collections per step.
2. Run the whole reference step in one C call that keeps its buffers for
   the fit, as the GLES path already does. This removes the allocations
   whatever the cause.
3. Split `tanhf` and the Adam pass across the product's threads. Cells are
   independent, so results keep their bits.
4. Allow FMA in the product behind a setting. It should roughly double the
   kernel on this CPU and it changes the low bits.
5. Keep a thread pool if step 1 shows thread starts matter.

## Reproduce

```sh
make fpr
export FPR_HOME="$PWD"
./fpr sol tests/sol-checks/ml.sol
gcc -O2 -Icompiler/cbits bench/sol-mm-kernel.c -lEGL -lGLESv2 -lm -lpthread -o mm
SOL_ML_BACKEND=cpu ./mm 5
SOL_ML_BACKEND=cpu SOL_ML_THREADS=1 ./mm 5
SOL_ML_BACKEND=cpu ./fpr sol bench/sol-train-adam.sol
SOL_ML_THREADS=1 SOL_ML_BACKEND=cpu ./fpr sol bench/sol-train-adam.sol
gcc -O3 -Icompiler/cbits bench/sol-train-step.c -lEGL -lGLESv2 -lm -lpthread -o step
SOL_ML_BACKEND=cpu ./step 512 1
SOL_ML_BACKEND=cpu ./fpr sol bench/sol-train-adam.sol verify | grep PARAMS | sha256sum
```

Drop the two GL libraries from the harness link line on a host whose build
has no GLES headers. The `verify` digest on x86-64 is `c1ea80d6…ed02bb`
before and after.
