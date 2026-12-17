# Full-batch Adam training on the Radeon RX 7600

On 18 December 2026, Sol trained three FP32 networks on Ubuntu 22.04.5
under WSL 2. The RX 7600 completed the same 24 updates **9.75–22.59 times
faster** than Sol's portable CPU path on a Ryzen 5 3600. The 256 → 512 → 128
tanh model had the most consistent large speedup. The widest ReLU model
showed substantial variation across GPU processes.

## Using the training API

With [Sol ML](../sol/lib/ml.sol) imported as M, call

```sol
(w2,b2,v2,c2) = M.trainAdam 1 24 0.002f x y w b v c;
prediction = M.mlp 1 w2 b2 v2 c2 testX;
```

The activation is 1 for ReLU or 2 for tanh. Supply a positive step count
and learning rate. For a batch of m rows, x has shape [m,k], targets y
have shape [m,n], and the two weight and bias pairs have shapes [k,h],
[h], [h,n] and [n]. All dimensions must be positive. The output layer
is linear. The objective is mean squared error over all m × n cells.

Each call starts with fresh optimizer state and returns four immutable
tensors. To preserve moments through 24 updates, request 24 steps in one
call. The API does not resume moments from a previous call or stream
minibatches. Existing standalone tensor operations retain their own
execution paths.

## What runs on the GPU

The [compute shader](../compiler/cbits/solml.c) uses four storage buffers.
Six uploads supply the inputs, targets and four parameter tensors once.
The CPU submits four shader dispatches per update with storage barriers.

1. Compute hidden activations with bias and ReLU or tanh.
2. Compute predictions and the MSE derivative, scaled by 2 / (m × n).
3. Multiply by the transpose of the original output weights, apply the
   activation derivative and advance the Adam bias correction powers.
4. Reduce both weight and bias gradients across the batch. Each invocation
   owns one parameter and updates its moments and value. Adam uses β₁ = 0.9,
   β₂ = 0.999 and ε = 10⁻⁸.

No intermediate gradients, activations, moments or parameters return to the
host between steps. One final readback returns both layers. The CPU handles
setup, command submission, error checks and unpacking. Data generation and
evaluation are outside the fit. The optimizer computes the loss derivative
directly without reducing a scalar loss each step.

On Linux, automatic mode tries GLES when all dimensions are at least 64
and each forward product has at least 1,048,576 multiply-adds. Unsupported
shapes or unavailable devices use the Sol reference loop. Explicit
`SOL_ML_BACKEND=cpu` keeps every operation on CPU. Forced `gles` reports
failure if the device cannot run the fit. A separate automatic-mode trace
on Mesa 23.2.1, GLES 3.1, D3D12 (AMD Radeon RX 7600) reported 96 dispatches,
six uploads and one readback per fit for all three networks.

## Training time

Times are wall-clock milliseconds per 24-step fit, including device
allocation, transfers, synchronization and final parameter unpacking.
Speedup divides the CPU median by the forced GLES median. Each row uses
a batch of 256. Widths are input → hidden → output.

| Network | Activation | Parameters | CPU ms | GLES ms | Auto ms | CPU / GLES |
|---|---|---:|---:|---:|---:|---:|
| 128 → 256 → 64 | ReLU | 49,472 | 325.879 | 22.820 | 22.120 | 14.28× |
| 256 → 512 → 128 | tanh | 197,248 | 1,195.758 | 52.927 | 48.417 | 22.59× |
| 512 → 1,024 → 256 | ReLU | 787,712 | 4,618.368 | 473.551 | 578.237 | 9.75× |

| Input width | CPU round medians (ms) | GLES round medians (ms) | GLES measured range (ms) |
|---|---:|---:|---:|
| 128 | 342.039 / 320.445 | 22.863 / 22.776 | 22.078–23.970 |
| 256 | 1,181.751 / 1,224.684 | 48.354 / 53.322 | 47.080–58.574 |
| 512 | 4,375.056 / 4,715.307 | 739.153 / 221.442 | 217.139–839.357 |

The largest model's pooled median falls between two distinct clusters.
Use the round medians for capacity planning. These runs do not establish
the cause of the spread. The CPU baseline uses Sol's existing packed
matrix operations and Adam with a cached input transpose. The GPU path
also fuses operations and avoids intermediate host allocations, so the
ratio measures the two complete implementations.

## Learning and numerical checks

The [benchmark](../bench/sol-train-adam.sol) learns to average adjacent
pairs of input features. It uses deterministic Park–Miller sequences with
separate seeds for training and 128 held-out examples. Each repeat starts
from the same weights, zero biases and fresh moments. The learning rate
is 0.002. Repeats measure timing variability at a fixed initialization.

| Input width | Train MSE before → after | Held-out MSE before → after | Largest absolute parameter difference |
|---|---|---|---:|
| 128 | 0.1678663 → 0.0269673 | 0.1680639 → 0.0685480 | 4.30 × 10⁻⁶ or less |
| 256 | 0.1813366 → 0.0061988 | 0.1819977 → 0.0463957 | 6.13 × 10⁻⁶ or less |
| 512 | 0.2026602 → 0.0058714 | 0.2050792 → 0.1325588 | 3.10 × 10⁻⁶ or less |

All three modes agreed to the printed loss precision. Separate verification
fits compared all 1,034,432 FP32 parameters. The largest model fits the
training set closely but generalizes less well on its higher-dimensional
task. Width, activation and task dimensionality vary, so these results
cannot isolate the effect of architecture on model quality.

## Reproduction

Rebuild the compiler, then run from the repository root. The two library
and adapter settings below are specific to this WSL machine. The existing
[WSL inference notes](2026-12-18-SOL-RESIDENT-GLES.md) describe the setup.

```sh
export FPR_HOME="$PWD"
export LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu:/usr/lib/wsl/lib
export MESA_D3D12_DEFAULT_ADAPTER_NAME="RX 7600"
./fpr sol tests/sol-checks/ml.sol
SOL_ML_BACKEND=gles ./fpr sol tests/sol-checks/fixtures/ml-adam.sol
SOL_ML_TRACE=1 SOL_ML_BACKEND=auto ./fpr sol bench/sol-train-adam.sol smoke
for mode in cpu gles auto gles cpu; do
  SOL_ML_BACKEND=$mode ./fpr sol bench/sol-train-adam.sol
done
```

The [raw CSV](../bench/2026-12-18-sol-adam.csv) contains all 60 fits.
Exclude trial 0 for each process and model. Divide ticks by 10,000 to
obtain milliseconds. Pool the remaining six forced runs per mode and model
and take the median. Auto has three measured fits per model. Startup, data
preparation, initial predictions, scoring and printing are excluded.

The optional `verify` argument runs one fit per model and prints a
`PARAMS,` line with concatenated hexadecimal FP32 bytes for W, b, V and c.
Decode the CPU and GLES lines in model order as little-endian floats
on x86-64 and compare corresponding values. Keep tracing off for timings.
