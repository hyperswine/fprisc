# Native FP-RISC on Debian x86-64

Measurement record, 15 December 2026 UTC. Tag `bench/linux-x64-2026-12-15` points
to `86c850b9974c42fed3ece91e79f5a2b313d13c14` (FP-RISC 0.23.0).

These are native Linux observations. WSL was unavailable. The cloud VM ran
Debian 13.7, kernel 6.18.64, on an AMD EPYC 9V45 with a four-CPU quota and
16 GiB memory limit. The compiler was built with GHC 9.6.6 and Cabal 3.10.3.0
using Debian packages, the default optimization level and four build jobs.

## Elapsed milliseconds per process

| Program | Input | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Median |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 5000000 | 627.74 | 633.31 | 645.86 | 676.36 | 659.01 | 645.86 |
| spectralnorm | 2000 | 531.25 | 507.16 | 506.39 | 489.27 | 521.03 | 507.16 |
| fannkuchredux | 10 | 410.03 | 403.99 | 454.24 | 419.30 | 399.61 | 410.03 |

Each row uses the [suite input](../tests/bench/clbg/SPEC.md). The timer
includes startup and stdout capture. Compilation and checksum verification
are outside it. All 18 executions, including one warm-up per row, matched
the checked-in MD5 values. The five measurements per program span roughly
8–13% of their median, so small differences need more runs.

## Repeat from the repository root with a built fpr

The suite's timer uses macOS time flags. This Linux equivalent uses Python's
monotonic performance counter. Run workloads serially and record the kernel
and CPU quota separately for a WSL comparison.

```sh
cd tests/bench/clbg
mkdir -p bin-fpr
for p in nbody spectralnorm fannkuchredux; do
  ../../../fpr build -o "bin-fpr/$p" "$p.fpr" || exit 1
done
python3 - <<'PY'
import hashlib, pathlib, statistics, subprocess, time

for name, arg in [('nbody', '5000000'), ('spectralnorm', '2000'), ('fannkuchredux', '10')]:
    expected = pathlib.Path(f'expected/{name}.md5').read_text().strip()
    samples = []
    for run in range(6):
        start = time.perf_counter_ns()
        output = subprocess.check_output([f'bin-fpr/{name}', arg], timeout=90)
        elapsed = (time.perf_counter_ns() - start) / 1e6
        if hashlib.md5(output).hexdigest() != expected:
            raise SystemExit(f'{name} output mismatch')
        if run:
            samples.append(elapsed)
    print(name, samples, statistics.median(samples))
PY
```
