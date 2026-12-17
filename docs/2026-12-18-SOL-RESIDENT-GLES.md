# Resident Sol inference on the Radeon RX 7600

Use `M.mlp` for a two-layer FP32 network whose hidden values do not need
to return to Sol. Use `M.denseAct` when training needs those values for
backpropagation. The original `M.dense` signature still works.

```sol
M = use "../sol/lib/ml".
# X is [batch,input], W is [input,hidden], V is [hidden,output].
# B and C are bias vectors of length hidden and output.
predict w b v c x = M.mlp 1 w b v c x.
hidden w b x = M.denseAct 1 w b x.
```

Activation codes are 0 for identity, 1 for ReLU and 2 for tanh. The second
layer is linear with bias. Both MLP widths must be positive. On GLES each
layer combines multiplication, bias and activation in one compute shader.
The first writes a shader storage buffer. A storage barrier makes it
available to the second shader. Only the final output is mapped to host memory.

The GLES context serializes calls. Five input slots retain the most recent
input, weights and biases. Slots up to 8 MiB each use a private byte copy
for exact content comparison. Larger buffers upload on each call. The
runtime never holds a VM pointer after returning. A new input can reuse
unchanged weights. The hidden and output buffers reuse matching allocations.
This is a bounded cache for one network at a time. Switching models can
evict data. Gradients and Adam state remain host tensors.

## Running on Linux

Build with EGL, GLVND and GLES 3.1 development headers installed. On this
Ubuntu WSL 2 machine the active WSLg display provides an EGL context through
Mesa D3D12. The local Homebrew-linked compiler needs the Ubuntu Mesa library
path. The adapter preference and library path below apply to this setup.

```sh
export MESA_D3D12_DEFAULT_ADAPTER_NAME="RX 7600"
export LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu:/usr/lib/wsl/lib
export FPR_HOME="$PWD"
./fpr sol tests/sol-checks/ml.sol
SOL_ML_BACKEND=gles ./fpr sol tests/sol-checks/fixtures/ml.sol
for mode in cpu gles auto; do
  SOL_ML_BACKEND=$mode ./fpr sol bench/sol-gles-wide.sol
  SOL_ML_BACKEND=$mode ./fpr sol bench/sol-toy-nets.sol
done
SOL_ML_BACKEND=gles ./fpr sol bench/sol-gles-wide.sol split
```

On Linux, unset or `auto` selects GLES when every dimension is at least
64 and each matrix product has at least 1,048,576 multiply-adds for a
two-layer MLP or 4,194,304 for a standalone product. This heuristic favors
repeated inference. Automatic dispatch falls back to CPU if the device
cannot run the operation. Use `cpu` for CPU-only execution, especially for
one-off calls. Forced `gles` fails on unavailable hardware or a disabled GPU.
`SOL_GPU=0` disables offload. Empty products require no shader.
`SOL_ML_TRACE=1` reports dispatch, upload and readback counts on stderr.
Tracing was off for all measured runs. The Apple Metal policy is unchanged.

## Wide inference results

Ubuntu 22.04.5, WSL 2, Ryzen 5 3600, AMD Radeon RX 7600, Mesa 23.2.1
OpenGL ES 3.1 over D3D12, 18 December 2026. The CPU uses Sol's portable
FP32 implementation. The [wide benchmark](../bench/sol-gles-wide.sol)
uses 256 rows and two square weight matrices. Split GLES executes separate
matrix products with bias and ReLU on the CPU. Fused GLES and auto use
`M.mlp`. Times include VM overhead, transfers and synchronization.

| Width | CPU ms | Split GLES ms | Fused GLES ms | Auto ms | CPU / fused | Split / fused | CPU / auto |
|---|---:|---:|---:|---:|---:|---:|---:|
| 32 | 0.313 | 1.805 | 1.081 | 0.301 | 0.29x | 1.67x | 1.04x |
| 64 | 0.977 | 1.829 | 0.888 | 1.298 | 1.10x | 2.06x | 0.75x |
| 128 | 3.305 | 2.443 | 1.325 | 1.324 | 2.49x | 1.84x | 2.50x |
| 256 | 11.801 | 2.959 | 1.575 | 1.704 | 7.49x | 1.88x | 6.92x |
| 512 | 50.117 | 3.830 | 2.227 | 2.092 | 22.50x | 1.72x | 23.96x |

At width 512, fusion and reuse cut GLES time from 3.830 to 2.227 ms.
At width 64 automatic selection was slower than CPU even though forced
GLES narrowly beat CPU. Auto first initialized the GPU at this width.
The excluded first calls there took about 166 and 171 ms, and the next few
calls were still variable. Width 128 was the first clear automatic win.
The automatic and forced modes measure separate processes, so differences
between automatic and forced timings include run-to-run variation.

A separate auto trace showed five initial uploads per GPU shape and
zero on all 28 repeated calls, with two dispatches and one readback each.
Forcing Mesa software rendering made auto select CPU at all widths with
identical outputs. Forced GLES rejected the software renderer.

The [wide samples](../bench/2026-12-18-resident-wide.csv) contain two rounds
in opposite order (GLES, auto, CPU, split, then reverse). Each median pools
14 calls, omitting trial 0 of each eight. All 320 SHA-256 digests matched
the preceding CPU reference at the corresponding width. Inputs are binary
fractions chosen for exact accumulation. Hashing is outside the timer.

## Toy training and prediction

The [toy suite](../bench/sol-toy-nets.sol) trains on 256 points for 160
full-batch Adam updates. Each process warms each case with seed 101 and
reports five measured seeds. Training times are milliseconds. Inference
times are microseconds per batch of 400, averaged over 100 predictions.
Scores are held-out accuracy (%) on XOR and circle and MSE on product.
Auto used the CPU for these shapes and matched its scores at every seed.

| Task | Model | CPU train | GLES train | Auto train | CPU batch | GLES batch | Auto batch | CPU score | GLES score |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| circle | linear | 24.43 | 238.23 | 23.72 | 13.20 | 628.38 | 13.64 | 48.00 | 48.00 |
| circle | relu 8 | 51.33 | 630.02 | 53.39 | 20.95 | 735.95 | 20.93 | 93.00 | 93.00 |
| circle | tanh 8 | 57.83 | 646.19 | 58.15 | 63.33 | 716.67 | 73.89 | 93.25 | 93.25 |
| circle | relu 32 | 65.48 | 654.79 | 63.83 | 53.33 | 750.68 | 56.26 | 94.25 | 94.25 |
| circle | tanh 32 | 87.78 | 642.14 | 94.84 | 219.21 | 715.89 | 219.21 | 91.50 | 91.50 |
| product | linear | 23.73 | 260.67 | 24.41 | 13.52 | 684.82 | 13.55 | 0.110556 | 0.110556 |
| product | relu 8 | 51.08 | 618.54 | 50.99 | 20.87 | 757.74 | 21.02 | 0.003361 | 0.003361 |
| product | tanh 8 | 57.74 | 639.93 | 57.50 | 58.80 | 713.74 | 59.89 | 0.002583 | 0.002576 |
| product | relu 32 | 65.51 | 664.53 | 63.03 | 49.39 | 723.61 | 54.32 | 0.001548 | 0.001548 |
| product | tanh 32 | 87.15 | 570.27 | 85.03 | 206.62 | 720.65 | 207.17 | 0.002149 | 0.002149 |
| xor | linear | 23.39 | 269.25 | 23.43 | 13.62 | 739.35 | 13.91 | 51.00 | 50.00 |
| xor | relu 8 | 54.60 | 655.75 | 51.64 | 29.78 | 603.49 | 21.57 | 99.75 | 99.75 |
| xor | tanh 8 | 58.05 | 575.82 | 57.10 | 64.82 | 569.98 | 63.27 | 98.00 | 98.00 |
| xor | relu 32 | 62.76 | 638.21 | 66.66 | 51.76 | 720.93 | 52.91 | 100.00 | 100.00 |
| xor | tanh 32 | 88.69 | 606.62 | 86.70 | 218.51 | 719.86 | 217.95 | 99.50 | 99.50 |

The [toy samples](../bench/2026-12-18-resident-toys.csv) include all 270
runs in CPU, GLES and auto order. Exclude warm-ups and take the median
over seeds for each column. One timing tick is 100 ns in both CSVs.
Small training steps still pay for reading activations and gradients back.
Floating-point rounding can change the fitted weights. Exact digest equality
for the synthetic wide test does not imply identical training trajectories.

See the [earlier per-product GPU results](2026-12-18-SOL-GLES-RX7600.md)
and [original toy tasks](2026-12-18-SOL-TOY-NETS.md) for background.
