# Randomized assembly quality checks

Run from a built FP-RISC checkout with GHC and Clang on Apple Silicon or
Linux x86-64/ARM64. Install GNU RISC-V binutils for the target matrix
(`riscv64-linux-gnu-as` or `riscv64-unknown-elf-as`). Each run needs an
empty output directory. Open its `index.html` for paired assembly and metrics.

## Reproduce a warning

```sh
runghc -icompiler -itests/asm-probes tests/asm-probes/Main.hs --seed 16 --count 1 \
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
runghc -icompiler -itests/asm-probes tests/asm-probes/Main.hs --seed 0 --count 17 \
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

## Composed programs and parser refusals

The first [assurance suite](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md)
pilot adds an opt-in family. The default generator keeps the classic seed
mapping. Include `-icompiler` for the repository's JSON reader.

```sh
runghc -icompiler -itests/asm-probes tests/asm-probes/Main.hs --composed \
  --seed 0 --count 16 --all-targets --out build/composed
runghc -icompiler -itests/asm-probes tests/asm-probes/Main.hs --composed \
  --seed 2 --count 1 --shrink --out build/composed-reduction
```

Each composed tree has four to nine operations. The root rotates through
branches, tuple destructuring, record projections, capturing lambdas and
option matches. Each child can nest any of these forms or arithmetic.
All subtrees return an Int in the same scope, so the existing reducer can
replace a parent with a child without leaking local variables. The 16
equivalence templates still wrap the result. Three more input pairs near
the tagged integer boundary exercise promotion. The independent evaluator
uses Haskell `Integer` throughout. See [Int semantics, section 4](2026-11-26-V1-SEMANTICS.md).

After a valid program passes, the harness deletes the final period on even
seeds or a closing parenthesis on odd seeds. The current compiler must exit
1 and report exactly one `parse` diagnostic with the expected kind and
zero-based position. A crash, unrelated refusal or malformed editor report
fails the run. Each directory includes `case.tsv` with the generator version,
seed, template, operations and targets. Inspect `invalid.fpr`, `invalid.expected`,
`invalid.json` and `invalid.txt` for the mutation and both diagnostic renderings.
Shrinking applies to assembly warnings only.

Pair comparisons measure probe minus base. Revision comparisons measure
current minus previous separately for both functions. Four or more extra
assembly instructions or any increase in direct calls, frame size, spills,
reloads, stores, self moves, reversed copies, adjacent duplicate stack loads,
overwritten stack stores, store/reload pairs or jumps to the following label
raise advisory warnings. Counts include cold paths and assembler pseudo-ops,
exclude main and helper bodies, and cannot establish that a rewrite is safe.
Use the named function metadata and side-by-side code to investigate.
Preserve effects, exceptions and strict evaluation when simplifying.

## Repeated comparisons, 20 December 2026

Composed seed 2 reduced to subtracting two copies of
`case (if x == y then None else Some x) of Some item -> item | None -> x`.
Both arms yield `x`. Inlining `Some` also leaves a scheduler check. The
reduced macOS AArch64 probe went from 54 instructions to 43. A literal
zero takes 22, but it only checks fuel at entry. Both the original and
reduced probes must check once for equal inputs and three times otherwise.

The native `fold-repeated-test` pass follows both outcomes of the entry
comparison through a bounded, acyclic suffix. It requires the same comparison
on the same operands, a proven common integer constant on both paths, and
preserves each path's scheduler checks. It declines division, checked raw
arithmetic, loads, stores, regions and other calls. The typed IR tests compare
results, traps and event sequences before and after simplification.

Matched compiler runs on the original seed 2 gave these static counts.

| ELF target | Instructions at codegen 319 | Instructions at 320 | Call sites |
| --- | ---: | ---: | ---: |
| AArch64 | 230 | 43 | 17 → 5 |
| x86-64 | 311 | 51 | 17 → 5 |
| RV64 | 262 | 53 | 17 → 5 |

The larger run used `--composed --all-targets --seed 0 --count 128` in
four consecutive batches of 32, each with its own output directory. On the M4
all 2,048 native outputs agreed with the evaluator. All 384 target assemblies
assembled, and all 128 mutations failed with the expected kind and position.
56 seeds triggered at least one advisory comparison between equivalent
functions. These comparisons use **one** compiler version. Only the table
above compares revisions.

### Follow-up cases identified at codegen 320

* Seed 18 repeats two distinct tests (`<` and `==`) inside a self-subtraction.
  The single-test proof declines. The AArch64 probe still takes 289
  instructions versus 22 for zero. Seed 114 nests another selection, while
  seed 82 repeats straight-line work separated by inlined entry ticks.
* All nine `repeat` seeds raised warnings. At seed 22 the AArch64 expression
  written twice takes 305 instructions versus 172 with explicit sharing.
  Six of eight `same-arms` seeds also warned. Seed 68 takes 257 instructions
  versus 140 for the body alone. Any sharing must preserve strict evaluation.
* RV64 flagged jumps to the next label on 29 seeds and adjacent reversed
  moves on six. Check final layout and register widths before removing either.

## Codegen 321 and the diagnostic checks (20 December 2026)

The native simplifier follows up to four independent comparison results
per path in acyclic functions of at most 32 blocks and 128 instructions.
It numbers exact integer expressions and transfers those numbers through
block arguments. A prior result can replace a calculation only if it
dominates the use and agrees on every feasible path. A repeated test of
the same SSA inputs keeps its earlier truth value. The analysis skips
division, mutable reads, user calls, region operations and loops. It
does not move calculations ahead of branches.

Two details matter for code size. Reusing a tagged literal across calls
can cost more than materializing it locally (seed 113). Forwarding an
argument without eliminating a comparison or arithmetic can add register
moves (seed 89). The pass therefore uses literals as evidence and requires
a reduction in arithmetic or comparisons. Separately, native lowering
compares the two arms of an `if` up to local renaming. It still evaluates
the condition once, including any trap or scheduler check.

### Matched results

Both runs used Composed v1, seeds 0–127, in batches starting at 0, 32,
64 and 96. The saved compiler binaries have Git blob IDs `dcf3dacb78ef`
(320) and `b7d42e557c25` (321). The generated programs, mutations,
expected answers and native output matched byte for byte. All 2,048 M4
answers matched the evaluator, all 384 ELF assemblies assembled and all
128 syntax mutations were rejected at the expected position. The three
target columns measure static assembly, including slow paths. Only native
Apple Silicon execution was tested.

| Target | Probe instructions 320 | Probe instructions 321 | Reduction | Base + probe 320 | Base + probe 321 |
| --- | ---: | ---: | ---: | ---: | ---: |
| AArch64 | 17,508 | 15,548 | 11.19% | 33,610 | 30,976 |
| x86-64 | 22,799 | 19,958 | 12.46% | 43,539 | 39,777 |
| RV64 | 20,540 | 18,250 | 11.15% | 39,433 | 36,412 |

The same 21 probes shrank on every target. The other 107 were unchanged.
No base function grew either. Probe call sites fell from 1,432 to 1,294
per target. On AArch64, seed 18 went from 289 to 66 instructions, seed
82 from 229 to 28, seed 22 from 305 to 187 and seed 68 from 257 to 140.

Pair warnings fell from 364 to 283 across all targets, affecting 51
seeds compared with 56 before. All six warnings by seed for identical
arms cleared. Seed 99 gained an RV64 copy-back warning relative to its
smaller base while the probe stayed at 180 instructions. All nine
`repeat` seeds still have at least one warning. For example, the explicit
sharing in seed 22 still saves 15 AArch64 instructions. These comparisons
do not measure execution time.

### Diagnostics

The generated syntax mutations above still check two failure kinds.
Additional cases in `tests/Diagnostics.hs` cover brackets, braces, strings
and periods between definitions. For the latter, the parser locates the
end of the previous expression before whitespace and comments, then
checks that inserting a period makes the entire file parse. If the repair
fails, the original parser diagnostic stands.

For FP-RISC and Sol, `UnboundName` includes a name and, when unique, a
nearby spelling from the same namespace. `TypeMismatch` carries expected
and actual types for direct argument conflicts. Symmetric constraints
report both types without guessing a direction. The editor receives
those facts separately from the text. The CLI and editor contracts have
checks in `tests/sol-checks/compile-options.sol` and
`lsp/test/compiler-check.js`.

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
runghc -icompiler -itests/asm-probes tests/asm-probes/Main.hs --count 0 --out build/soak
./fpr sol tests/asm-probes/check.sol
```

Ctrl-C stops continuous mode. It keeps the last completed 100-case batch and
the live batch, rotates its private cache, and appends results.tsv throughout.
Copy important examples out before rotation. Reproduce older ones by seed.
The Sol smoke uses build/asm-ci (override with ASM_OUT). Pushes and PRs
exercise classic seed 16 plus composed seeds 16 and 17 in the `composed/`
subdirectory. The nightly check rotates 32 seeds per family. CI retains reports and failing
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
