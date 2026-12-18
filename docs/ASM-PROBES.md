# Randomized assembly quality checks

Run from a built FP-RISC checkout with GHC and Clang on Apple Silicon or
Linux x86-64/ARM64. Install GNU RISC-V binutils for the target matrix
(`riscv64-linux-gnu-as` or `riscv64-unknown-elf-as`). Each run needs an
empty output directory. Open its `index.html` for paired assembly and metrics.

## Reproduce a warning

```sh
runghc -itests/asm-probes tests/asm-probes/Main.hs --seed 16 --count 1 \
  --shrink --cycles --out build/replay16
```

The harness keeps the original case, source, expected and actual output,
assembly, per-target TSV and warning list. The reducer tries smaller subtrees
and simpler literals in increasing source length, regenerating both functions
and the oracle. It accepts a candidate only when the same target, comparison
and metric still warn. Revision warnings take priority. The final candidate is
rechecked and saved under `minimal/`. This is a local minimum for one warning
within the template. A compiler failure or wrong answer stops the run with
the input preserved, including a failing reduction trial.

## Compare compilers and targets

```sh
runghc -itests/asm-probes tests/asm-probes/Main.hs --seed 0 --count 17 \
  --baseline /absolute/path/to/older/fpr --all-targets --out build/revisions
```

The default current compiler is `./fpr`. Use `--compiler PATH` to override
it. The current checkout supplies its modules. For a baseline checkout set
`ASM_BASELINE_HOME` to its root. Otherwise the baseline resolves its own
installation without inheriting FPR_HOME. The report records version strings
and git blob IDs of the executable paths, which can be launchers. Use distinct
builds of known revisions for release decisions.

Each seed generates a bounded integer tree and a pair of equivalent functions.
The 16 rotating templates exercise arithmetic identities, constant expressions,
unused bindings, sharing, identical branches, recursion, a tail loop, tuples,
records, pattern matching and higher-order calls. Seeds 6 and 16 preserve
two pilot examples. The current compiler runs the source natively on five
input pairs. Both functions must match the independent Haskell evaluator.
The matrix compiles and assembles the same source on both revisions for
AArch64, x86-64 and RV64 ELF. It does not execute the foreign objects.
Without --all-targets, the harness inspects the native target.

Pair comparisons measure probe minus base. Revision comparisons measure
current minus previous separately for both functions. Four or more extra
assembly instructions or any increase in direct calls, frame size, spills,
reloads, stores, self moves, reversed copies, adjacent duplicate stack loads,
overwritten stack stores, store/reload pairs or jumps to the following label
raise advisory warnings. Counts include cold paths and assembler pseudo-ops,
exclude main and helper bodies, and cannot establish that a rewrite is safe.
Use the named function metadata and side-by-side code to investigate.
Preserve effects, exceptions and strict evaluation when simplifying.

## Hardware counters

With --cycles, all selected original cases also get two native executables that
call the corresponding function 200,000 times with varying inputs. Seven
paired launches alternate order and check matching checksums. Inspect
`cycles.tsv` for raw counts. macOS uses process rusage hardware cycles.
Linux requests inherited user cycles via perf_event_open and needs access
to hardware counters. A missing counter fails the requested measurement.
These totals include process startup and the driver. They are sensitive
to scheduling and core selection. Compare medians within one machine.

## Continuous testing

```sh
runghc -itests/asm-probes tests/asm-probes/Main.hs --count 0 --out build/soak
./fpr sol tests/asm-probes/check.sol
```

Ctrl-C stops continuous mode. It keeps the last completed 100-case batch and
the live batch, rotates its private cache, and appends results.tsv throughout.
Copy important examples out before rotation. Reproduce older ones by seed.
The Sol smoke uses build/asm-ci (override with ASM_OUT). CI tests seed 16 on
pushes and PRs and rotates 32 seeds nightly. It retains reports and failing
inputs for 14 days. Hosted checks omit hardware counters and the optional
baseline. Detector fixtures run on every invocation.

## Initial M4 observations, 2026-12-18

On checkout 13305c2f, 0.24.0-dev and installed 0.23.0 showed no metric
differences across seeds 0–16 and the three ELF targets. Eleven cases raised
pair warnings. All 170 native results agreed with the evaluator.

Seed 16 repeated a pure expression instead of binding it once. Static counts
were 156 to 271 on AArch64, 195 to 370 on x86-64 and 184 to 320 on RV64.
The x86-64 allocator also reported ten more reloads and ten more stores.
The reduced ARM64 case retained a 54 to 70 instruction difference.

```fpr
base x y = t = (y + y); t + t.
probe x y = (y + y) + (y + y).
```

Two sets of seven paired launches of the original on macOS gave median
cycles of 16,913,581 vs 18,154,711 and 18,226,427 vs 20,356,452.
The measurements motivate testing common subexpression elimination.
They do not establish a general speedup.

## Exact Int optimisation rerun, 2026-12-18

Compared the saved 0.24.0-dev compiler at 13305c2f (codegen revision 318)
against the same checkout with revision 319. The local typed IR pass folds
neutral operands, self-subtraction and zero products, shares repeated exact
Int arithmetic within a block, and removes unused exact arithmetic chains.
It leaves the runtime-call classification intact for the allocator. Calls
and safepoints invalidate sharing. Division and checked raw arithmetic stay
ordered, including when their result is multiplied by zero.

Seeds 0–16 produced the following total static instruction counts in
`probe` only. Both compilers assembled for all targets. All 170 results
on the native M4 matched the oracle. No measured revision metric increased.
Five seeds still warned against their equivalent function, down from eleven.

| Target | Before | After | Reduction | Seed 16 |
| --- | ---: | ---: | ---: | ---: |
| ARM64 | 1600 | 1099 | 31.3% | 271 → 125 |
| x86-64 | 1852 | 1201 | 35.2% | 370 → 149 |
| RV64 | 1886 | 1296 | 31.3% | 320 → 147 |

The separate original pilot corpus of 50 ARM64 programs went from 3675 to
2673 probe instructions and 34 to 8 warnings. All 500 outputs agreed.
The pilot uses an older generator with different seeds.

### M4 cycle measurements

Built each identical probe driver with the two compiler binaries, linked
with cycles.c, and ran one warm-up pair followed by 21 measured pairs per
seed per length. Alternated compiler order and shuffled seed order per round.
All checksums matched. The table reports percentage reduction in median
whole-process hardware cycles and the number of faster runs at the longer
length. A negative reduction means more cycles.

| Seed | Pattern | 200k | 2M | Faster at 2M |
| --- | --- | ---: | ---: | ---: |
| 0 | Add zero | 1.6% | 0.7% | 14/21 |
| 1 | Multiply by one | −1.1% | 0.1% | 13/21 |
| 2 | Self-subtraction | 2.9% | 8.8% | 21/21 |
| 5 | Dead computation | 1.9% | 15.4% | 21/21 |
| 6 | Repetition | 1.9% | 1.8% | 15/21 |
| 8 | Subtract zero | 2.5% | 0.6% | 9/21 |
| 16 | Repetition | 8.8% | 36.5% | 21/21 |

Seed 16 fell from 15,610,080 to 14,230,435 cycles at 200k and from
46,271,788 to 29,396,954 at 2M. Treat small or inconsistent differences
as inconclusive. The corpus deliberately stresses these transformations
and does not estimate application-wide performance.
