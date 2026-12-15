# Pure Sol model dispatch on Apple M4

[models.sol](../tests/bench/parmap/models.sol) fits three one-dimensional
models in Sol. Integer least squares recovers slope 3 and intercept 17.
A quadratic fit uses F64 coefficients (1.25097, −0.5, 0.37349). The
classifier learns signed counts from 512 even coordinates and sums eight
integer Cauchy radial basis responses. It classifies 508 of 512 unseen odd
coordinates correctly on this synthetic two-band problem. This is an
interpolation check, with prototype spacing chosen for the task.

## Observed execution

The table gives CPU lanes or Metal during the final 30 of 120 calls in
a diagnostic run. Lanes represent work slices. macOS schedules the threads.

| Rows | Linear | Quadratic | Classifier |
|---:|---:|---:|---:|
| 1,024 | 1 | 1 | 1 |
| 4,096 | 1 | 1 | 2 |
| 32,768 | 2 | 4 | 10 |
| 131,072 | 10 | 10 | 10 |
| 524,288 | 10 | 10 | Metal |
| 1,048,576 | 10 | 10 | Metal |

At 1,048,576 rows the classifier took 13,843 µs on one lane, 3,204 µs
on automatic CPU, 1,031 µs on forced Metal and 1,062 µs on automatic
dispatch. The linear model stayed on CPU, where automatic CPU took 321 µs
against 776 µs on Metal. The F64 model is ineligible for integer Metal.
Even forced Metal uses the CPU for that model.

There was a missed opportunity at 131,072 classifier rows. Forced Metal
measured 309 µs against 473 µs on automatic CPU. A sustained trace recorded
47 preparations, three GPU probes and 70 CPU selections. The policy kept
using CPU after those probes. A cold short process can finish entirely on
CPU during asynchronous shader preparation.

## Reproduction

Run from a built FP-RISC checkout. Use smoke for an interpreter comparison.
The [measurements](../bench/2026-12-15-sol-models.json) report median
Vector.Lin.map time for calls 11–25 across three rotated runs per mode.
Training, input creation and reading one sampled prediction per call are
outside the timer. All sampled predictions agreed across modes. Backend
counts come from separate trace runs. The smoke comparison used 1,033 rows.
These timings describe inference only.

```sh
export FPR_HOME="$PWD" SOL_JIT_STATS=1
model=tests/bench/parmap/models.sol
SOL_JIT=0 ./fpr sol "$model" smoke
SOL_MAP_CORES=1 SOL_METAL_MAP=cpu ./fpr sol "$model"
SOL_METAL_MAP=cpu ./fpr sol "$model"
SOL_METAL_MAP=metal ./fpr sol "$model"
./fpr sol "$model"
SOL_PAR_TRACE=1 SOL_METAL_TRACE=1 SOL_JIT_DEBUG=1 ./fpr sol "$model" sustained
```
