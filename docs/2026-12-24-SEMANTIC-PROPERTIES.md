# FP-RISC semantic property tests

24 December 2026 · Generator v2 · [Assurance proposal](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md)

A compiler can return the same wrong answer in native FP-RISC and Sol.
The [generator and evaluator](../tests/assurance/Programs.hs) therefore
compute the expected output in Haskell using exact integers, independently
of FP-RISC inference, optimization and execution. The [assembly probes](ASM-PROBES.md)
continue to check code quality separately.

## What CI runs

The [Sol regression runner](../tests/run.sol) invokes
[assurance](../tests/sol-checks/assurance.sol) as part of the existing
`sol-checks` job. Each seed supplies a valid program and one invalid variant.

| Trigger | First seed | Valid programs | Invalid variants |
| --- | --- | ---: | ---: |
| Push to main, pull request or manual run | 0 | 16 | 16 |
| Nightly | `256 × GITHUB_RUN_NUMBER` | 256 | 256 |

A retry uses the same seeds. Distinct nightly run numbers have disjoint
blocks. For example, run 1209 covers 309504 through 309759. A local
`--nightly` run defaults to run number 1 unless you supply another.

Every block of 16 exercises all 16 outer operations. Each expression
combines four to eight operations. The four inputs are −3, 0, 1 and 5.
The shared subset covers arithmetic across the tagged-integer boundary,
conditions, tuples, records, closures, option and list patterns, ordered
folds, mapping, vectors, UTF-8 byte lengths and bounded recursion.
These cases exercise expressions, evaluation, values and patterns in
[sections 3–6 of the semantics](2026-11-26-V1-SEMANTICS.md).

Each seed wraps the expression in an ordered callback pipeline. Every
fourth seed also builds a persistent map with six to ten keys. Its signed
hashes differ above bit 63. After a removal and an update, the generated
program checks both the original bindings and the new snapshot.

The [runner](../tests/assurance/Runner.hs) executes each valid program in
Sol and in two native builds. The second build disables list and vector
fusion and the keyed and snoc fold shortcuts. All three results must
match the independent evaluator exactly. The invalid variants rotate
through a non-Boolean condition, an unbound name and losing or duplicating
a linear value. Native and Sol must both reject them with exit 1 and the
expected diagnostic. A timeout or unrelated rejection fails the check.

This first subset does not cover actor schedules, effects, resource
bounds, floating point or execution on other architectures.

## Run or replay locally

Run from the repository root with GHC, `runghc`, the native build tools
and the matching Sol launcher on PATH. Choose a fresh output directory
for each run. Without `FPR_ASSURANCE_OUT`, the Sol launcher uses a
temporary directory.

```sh
make fpr
FPR_ASSURANCE_OUT=build/fixed sol tests/run.sol --only assurance
GITHUB_RUN_NUMBER=1209 FPR_ASSURANCE_OUT=build/nightly sol tests/run.sol --only assurance --nightly
runghc -itests/assurance tests/assurance/Main.hs build/replay-309504 --seed 309504
```

## From failure to regression

The first failure stops the campaign. The runner repeats it, tries up
to 48 smaller expressions and rechecks the final candidate. It keeps the
same backend, variant and failure category. A reduced invalid case must
also have a passing valid counterpart. Intermittent failures stay red
without producing a misleading permanent fixture. Each subprocess has a
90-second deadline. A timeout or process launch error leaves the original
input for investigation.

Download the `semantic-properties` artifact from the failed run. CI keeps
it for 14 days. The campaign manifest and `results.tsv` identify the
seed range, exercised operations and outcomes. The `cases/<seed>/`
directory contains sources, expectations, process logs and a replay
command. Use the same checkout for seed replay.

A reproducible failure automatically creates a standalone `.fpr` file
and its `.expected` or `.refused` companion under `regressions/`.
After reviewing the generated source, replay it directly and keep the pair
with the compiler fix. For an artifact unpacked in `build/failure`, run

```sh
./fpr sol tests/sol-checks/conformance.sol --fixtures build/failure/regressions
cp -n build/failure/regressions/* tests/conformance/
```

The [conformance suite](../tests/sol-checks/conformance.sol) discovers
the files on subsequent runs, even if the generator later changes. CI
has read-only repository access and leaves committing the fixture to
the fix author.
