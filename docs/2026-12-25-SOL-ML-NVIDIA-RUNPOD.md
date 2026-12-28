# Sol GPU training on NVIDIA (RunPod) and a PyTorch comparison

On 25 December 2026, Sol 0.24.0's `M.trainAdam` ran unchanged on an NVIDIA
RTX PRO 4000 Blackwell rented from RunPod. The same GLES 3.1 compute shaders
that drive the Radeon RX 7600 under WSL passed the Adam check and fitted the
three benchmark networks **6.5 to 7.4 times faster than the RX 7600**.
Against PyTorch 2.15 with CUDA on the same pod, Sol was faster on the two
smaller networks and slower on the largest. Sol's portable CPU path is 11 to
31 times slower than PyTorch's CPU path. Cloud cost was about US$0.10.

Follows [GPU backpropagation and Adam](2026-12-18-SOL-GPU-ADAM.md), which
defines the benchmark and the training API.

## Results

Wall-clock milliseconds for one 24-step full-batch fit at batch 256,
including uploads, synchronization and the final parameter readback. Each
figure is a median that excludes trial 0 of every process. Widths are
input → hidden → output.

| Network | Sol GLES, RX 7600 | Sol GLES, RTX PRO 4000 | PyTorch CUDA, RTX PRO 4000 | Sol / PyTorch on the 4000 |
|---|---:|---:|---:|---:|
| 128 → 256 → 64, ReLU | 20.49 | 3.13 | 17.10–24.99 | 0.13–0.18× |
| 256 → 512 → 128, tanh | 50.69 | 7.34 | 17.31–18.21 | 0.40–0.42× |
| 512 → 1,024 → 256, ReLU | 219.82 | 29.74 | 18.53–19.36 | 1.54–1.61× |

The PyTorch range is the two process medians. PyTorch's time is nearly
constant across the three sizes, about 0.7 ms per step, so it measures
per-step framework overhead. Sol's time grows about four times per doubling
of the widths. The crossover lies between the second and third networks.
These runs do not show how either scales beyond 787,712 parameters.

| Network | Sol CPU, Ryzen 5 3600 | PyTorch CPU, Ryzen 5 3600 | PyTorch DirectML, RX 7600 | Sol CPU, EPYC 7443 pod | PyTorch CPU, same pod |
|---|---:|---:|---:|---:|---:|
| 128 → 256 → 64 | 294.33 | 27.27–27.75 | 156.86 | 271.92–286.26 | 93.63 |
| 256 → 512 → 128 | 1,197.79 | 49.08–51.87 | 164.51 | 1,070.09–1,096.05 | 109.57 |
| 512 → 1,024 → 256 | 4,682.36 | 151.58–154.18 | 235.24 | 3,919.15–4,014.20 | 209.41 |

On the PC, PyTorch used six threads. Sol's GLES path on the RX 7600 roughly
ties PyTorch's CPU path on the two smaller networks and is 1.4 times slower
on the largest. It beats DirectML, the only PyTorch route to that card, by
3.2 to 7.7 times on the smaller two. DirectML ran one Adam operation
(`aten::lerp`) on the CPU. On the pod, PyTorch started 24 threads on a
container limited to 9 vCPUs, and its smallest-network times varied from
24.63 to 93.63 ms. Treat the pod's PyTorch CPU column as indicative.

Numerical checks on the pod:

- Train and held-out MSE matched the 18 December values to the printed
  precision in CPU, GLES and automatic modes.
- Largest absolute difference between CPU and GLES parameters: 4.30 × 10⁻⁶,
  1.87 × 10⁻⁶ and 3.10 × 10⁻⁶ across 49,472, 197,248 and 787,712 values.
- Automatic mode selected GLES for all three networks.
- `tests/sol-checks/ml.sol` and the forced-GLES `ml-adam.sol` fixture passed.
  The renderer string was `NVIDIA RTX PRO 4000 Blackwell/PCIe/SSE2`, OpenGL ES
  3.2, driver 595.112.13.

PyTorch trains the same model shape on different random data and reaches a
final training MSE of 0.02664, 0.00635 and 0.00564, against Sol's 0.02697,
0.00620 and 0.00587. This is a plausibility check, not a parity test.

## What the pod needed

RunPod containers receive NVIDIA's compute libraries (CUDA, OpenCL, NVML) but
no EGL or GLES vendor library, even with `NVIDIA_DRIVER_CAPABILITIES=all`.
Sol's `es_init` therefore finds no device. The setup used for the recorded
run downloaded NVIDIA's installer for the host's exact driver version,
extracted it without installing, copied eight graphics libraries to a
private directory and pointed GLVND at them with
`__EGL_VENDOR_LIBRARY_DIRS`. The 423 MB download and extraction took about
two minutes. The kernel driver and `/dev/nvidia*` devices are already
present, and `eglGetDisplay(EGL_DEFAULT_DISPLAY)` works without a display
server. That setup was a shell script. This tree is Sol-only
(`tools/sol-only-check.sol`), so the script is not kept here; the copy used
for the run is in `0bd86a89`.

The pod image was `runpod/base:3.1.1-cuda1320-ubuntu2404` for the first run
and `runpod/pytorch:3.1.1-cu1320-torch2150-ubuntu2404` for the comparison,
both on Secure Cloud in EU-RO-1 at US$0.57 per hour. An earlier Community
Cloud pod could not resolve its image registry and was deleted unused.

## Gaps in the 0.24.0 Linux release

1. **The release binary has no GLES training path.** `solml.c` enables it only
   when `<GLES3/gl31.h>` is present at build time, which the release build
   evidently lacked. `strings` finds neither shader in the released `fpr`; forced
   `gles` reports "GLES Adam training unavailable or failed". A source build
   of `v0.24.0` on a host with the headers contains both.
2. **It needs glibc 2.36.** Ubuntu 22.04 (2.35), including the WSL machine,
   cannot start it. This matches the stated requirement in the
   [release record](2026-12-23-FPRISC-0.24.0-RELEASE.md).

The measurements here use a source build of `v0.24.0` (138106ad) made on the
WSL machine with GHC 9.8.2, shipped to the pod with its non-glibc libraries
and run against Ubuntu 24.04's glibc 2.39.

## Next steps for speed

Sol's remaining cost is arithmetic in the matrix products. The fused
dispatch structure already beats PyTorch's per-step overhead.

**Shader (GLES).** Every stage of the
[training shader](../compiler/cbits/solml.c) computes one output cell per
invocation with a scalar loop, and three of the four stages read a matrix
down a column (`p[j*h+col]`), which touches a new cache line on every
iteration.

1. Time each of the four stages with a GL timer query at the largest size
   before changing anything. The parameter stage does (k·h + h·n)·m
   multiply-adds, 43% of the total at that size, and both of its reads
   are strided.
2. Keep a transposed copy of the weights on the device so every inner loop
   reads contiguous memory. This needs one extra buffer and a transpose per
   step.
3. Declare the buffers as `vec4` arrays and accumulate with `dot`, which
   quarters the loads per multiply-add.
4. Compute several adjacent output cells per invocation so they share the
   row loads.
5. Compile one program per shape with constant loop bounds, cached by shape,
   so the driver can unroll.

Steps 2 to 5 keep one code path for AMD and NVIDIA. Their gains are
unmeasured. A CUDA or OpenCL backend calling a tuned GEMM would match
PyTorch's scaling on NVIDIA at the cost of a second backend. The pod already
exposes `libnvidia-opencl`, so OpenCL would also remove the driver download.

**Portable CPU.** [`host_mm`](../compiler/cbits/solml.c) is a single-threaded
i-p-j loop built with `-O3` and no vector target. Apple hosts call Accelerate
instead.

1. Split the outer loop across threads with pthreads. Output rows are
   independent.
2. Add an AVX2 and FMA kernel selected at run time, with the current loop as
   the fallback, and block the loop over k so a tile of B stays in cache.
3. Alternatively link OpenBLAS on Linux as Accelerate is linked on macOS.
   This is the least code and the largest dependency, and the release would
   have to bundle it.

Steps 1 and 2 are done, without FMA so that results keep their bits: see
[the threaded AVX2 product](2026-12-25-SOL-ML-CPU-MATMUL.md).

PyTorch's 11 to 31 times lead on the same Ryzen bounds what steps 1 and 2
can recover. A new kernel changes the FP32 summation order, so results will
differ from the current CPU path in the last bits, as backends already do.

## Reproduce

On a pod with an NVIDIA GPU and a Sol build that contains the GLES path,
after the EGL and GLES libraries above are on the process environment:

```sh
export FPR_HOME="$PWD"
SOL_ML_TRACE=1 SOL_ML_BACKEND=gles ./fpr sol tests/sol-checks/fixtures/ml-adam.sol
for mode in cpu gles auto gles cpu; do
  SOL_ML_BACKEND=$mode ./fpr sol bench/sol-train-adam.sol
done
```

The PyTorch comparison timed host tensors in, 24 Adam updates and parameters
back on the host, the same span as Sol's fit, on `cuda`, `cpu` and DirectML
(`dml`). That comparison was a Python script. This tree is Sol-only, so the
script is not kept here; the copy used for the run is in `0bd86a89`.

[Sol samples](../bench/2026-12-25-sol-adam-nvidia.csv) hold every fit from the
WSL machine (`pc-rx7600`) and both pods. Divide ticks by 10,000 for
milliseconds and drop trial 0. [PyTorch samples](../bench/2026-12-25-torch-adam.csv)
hold each process's first-trial, median and minimum times. The WSL medians
pool three fits per mode and the pod GLES medians six.
