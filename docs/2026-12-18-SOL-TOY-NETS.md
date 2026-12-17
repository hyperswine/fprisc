# Toy neural networks in Sol on Ubuntu WSL 2

The [current benchmark](2026-12-18-SOL-RESIDENT-GLES.md) uses fused operations.
The figures below describe the original CPU implementation.

18 December 2026 • FP-RISC `8d1ab0efb38437ee83a3feb5a67c15f7d1599388`

**ReLU 32 led on all three tasks.** Its median test accuracy reached 100% on
XOR and 94.25% on the circle. Its multiplication error was about 71 times
smaller than the linear baseline. On XOR, increasing the hidden width from 8 to 32 yielded only one more correct prediction at the median (400 vs 399).
ReLU 8 processed 400 XOR points in 46.59 µs, compared with 111.59 µs for
ReLU 32. For quick classification experiments, start with ReLU 8.

## Held-out results

For XOR and Circle the score is **accuracy (%)**, higher is better. For Product
it is **mean squared error**, lower is better. The range gives the lowest and
highest scores across five initializations. Times are wall-clock medians for
a full training run and one batch of 400 predictions.

| Task | Model | Parameters | Test score | Seed range | Train (ms) | Batch (µs) |
|---|---|---:|---:|---:|---:|---:|
| XOR | Linear | 3 | 51.00 | 50.00 to 51.50 | 25.72 | 12.68 |
| XOR | ReLU 8 | 33 | 99.75 | 97.50 to 100.00 | 59.90 | 46.59 |
| XOR | tanh 8 | 33 | 98.00 | 93.50 to 99.25 | 65.75 | 93.03 |
| XOR | ReLU 32 | 129 | 100.00 | 98.75 to 100.00 | 78.16 | 111.59 |
| XOR | tanh 32 | 129 | 99.50 | 98.00 to 100.00 | 97.76 | 283.08 |
| Circle | Linear | 3 | 48.00 | 48.00 to 48.00 | 24.67 | 13.40 |
| Circle | ReLU 8 | 33 | 93.00 | 91.50 to 95.25 | 60.83 | 43.97 |
| Circle | tanh 8 | 33 | 93.25 | 92.00 to 94.75 | 68.67 | 103.87 |
| Circle | ReLU 32 | 129 | 94.25 | 93.75 to 96.00 | 79.29 | 112.40 |
| Circle | tanh 32 | 129 | 91.50 | 91.00 to 92.50 | 95.90 | 274.95 |
| Product | Linear | 3 | 0.110556 | 0.110556 to 0.110556 | 26.57 | 14.95 |
| Product | ReLU 8 | 33 | 0.003361 | 0.001915 to 0.003984 | 60.53 | 49.21 |
| Product | tanh 8 | 33 | 0.002583 | 0.001112 to 0.005495 | 68.75 | 93.70 |
| Product | ReLU 32 | 129 | 0.001548 | 0.001470 to 0.002282 | 77.50 | 106.33 |
| Product | tanh 32 | 129 | 0.002149 | 0.001806 to 0.002658 | 105.12 | 280.78 |

The circle had 192 positive test points out of 400. Always predicting the
majority class would score 52%. The 32-unit tanh model lost 1.75 percentage
points relative to tanh 8 on this task, despite taking over twice as long per
prediction batch. The results describe these grids and a fixed training budget.
The seed ranges overlap for several models, and a perfect median on XOR
still includes a run at 98.75%.

## What ran

- The [Sol benchmark](../bench/sol-toy-nets.sol) builds a linear layer with
  bias and four networks with a single hidden layer. Each network has two
  inputs, 8 or 32 ReLU or tanh units, and one linear output. All layers have
  trainable biases. The script implements backpropagation with
  [Sol's packed FP32 tensors](../sol/lib/ml.sol).
- Each axis uses evenly spaced cell midpoints in (−1, 1). Training uses a
  16 × 16 grid and evaluation a disjoint 20 × 20 grid. This measures
  interpolation on noiseless synthetic data. The grids stay fixed across seeds.
- XOR is positive when the inputs have opposite signs. Circle is positive
  when x² + y² < 0.64. Labels are +1 and −1, and a prediction above zero
  selects the positive class. Product predicts x × y directly.
- Weights start in approximately [−1, 1] using a Park–Miller sequence.
  Biases start at zero. All models optimize mean squared error with 160
  full-batch Adam updates at a learning rate of 0.03. No early stopping.
- CPU execution on an AMD Ryzen 5 3600 with 12 logical CPUs, Ubuntu 22.04
  under WSL 2, kernel `6.18.58.1-microsoft-standard-WSL2`. The CLI reported
  `fpr 0.24.0-dev`. Three fresh Sol processes ran sequentially.

## Timing and checks

Each process ran every task and model once with seed 101 as a warm-up,
then with seeds 202, 303, 404, 505 and 606. Even seeds reverse model order.
The [raw CSV](../bench/2026-12-18-sol-toy-nets.csv) contains 225 measured
trials and 45 warm-ups. For each seed, take the median duration across three
processes, then the median across the five seeds. Scores matched across
processes at the precision printed by Sol.

`Sys.mtime` ticks are 100 ns. Divide training ticks by 10,000 for milliseconds.
Divide inference ticks by 1,000 for microseconds per batch because each
trial times a loop of 100 forward passes. Both timers include Sol loop
overhead. They exclude process startup, data preparation, initialization,
scoring and printing. Batch inference excludes conversion to class labels.

The packed ML checks passed. Each run checked that training loss did not
increase and that the last timed prediction batch matched the untimed one.
The seed-101 scores also matched with `SOL_JIT=0`.

## Reproduce

From the FP-RISC root with a rebuilt `fpr`, place the script in `bench/`.
The smoke command runs all 15 model and task combinations once.

```sh
./fpr sol tests/sol-checks/ml.sol
export SOL_ML_BACKEND=cpu
./fpr sol bench/sol-toy-nets.sol smoke
mkdir -p build/toy-nets
for pass in 1 2 3; do
  ./fpr sol bench/sol-toy-nets.sol > "build/toy-nets/pass-$pass.log" || exit 1
done
```

Each output row begins with `NN`, followed by task, activation, width, seed,
initial and final training MSE, test MSE, test hits (−1 for regression),
training ticks and inference ticks. The CSV leaves regression hits empty
and adds the converted durations, warm-up flag and process number.
