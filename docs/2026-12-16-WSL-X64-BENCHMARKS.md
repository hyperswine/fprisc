# Native FP-RISC on Ubuntu WSL 2 x86-64

Tested FP-RISC `6fc6ffd75ca049d302d3732a3dd3531933e19179`.

All 18 executions matched the suite MD5 checksums. Each program ran once
to warm up and five more times for measurement. Elapsed milliseconds
include process startup and output capture, excluding compilation and
checksum verification. Programs ran serially.

| Program | Input | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 | Median (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|
| nbody | 5000000 | 1072.21 | 1003.12 | 958.52 | 1018.20 | 952.24 | 1003.12 |
| spectralnorm | 2000 | 1012.51 | 982.97 | 977.72 | 990.55 | 983.18 | 983.18 |
| fannkuchredux | 10 | 614.44 | 630.32 | 620.23 | 605.43 | 648.17 | 620.23 |

## Environment and reproduction

Ubuntu 22.04.5 LTS under WSL 2, kernel `6.18.58.1-microsoft-standard-WSL2`,
AMD Ryzen 5 3600, 12 logical CPUs and 15.6 GiB visible memory. The CPU
controller reported `max 100000` (no cgroup quota). Measurements were
taken on 16 December 2026 AEDT. The Debian baseline used a different CPU,
kernel and toolchain, so these differences cannot isolate WSL overhead.

FP-RISC was built with GHC 9.8.2 and Cabal 3.18.1.0 at `-O1`.
The CLI reports `0.24.0-dev` and the Cabal package declares `0.23.0`.
The local build used Homebrew libgit2 1.9.8, libarchive 3.8.11 and curl
8.24.0 with the Homebrew glibc loader and RPATH on the compiler binary.

Follow the [Debian benchmark instructions](2026-12-15-LINUX-X64-BENCHMARKS.md)
using the revisions above. Only documentation changed between the earlier
benchmark tag and the tested source in each repository.
