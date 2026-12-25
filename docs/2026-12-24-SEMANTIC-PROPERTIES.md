# FP-RISC semantic property tests

24 December 2026 · Generator v3 (25 December) · [Assurance proposal](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md)

A compiler can return the same wrong answer in native FP-RISC and Sol, so
comparing the two is not enough. This suite works out what a program must
print in Haskell, from the [written semantics](2026-11-26-V1-SEMANTICS.md)
and with exact numbers. It uses none of the compiler's inference, lowering
or runtime. Then it asks every place the program can run.

What a program costs is a separate question, held by the
[kernel costs](2026-12-25-KERNEL-COSTS.md) and the [assembly probes](ASM-PROBES.md).

## What is generated

| | |
| --- | --- |
| **Form** | One construct or library function: its types, its text and its meaning ([Forms](../tests/assurance/Forms.hs)). 306 forms run on both hosts. 106 more need the fixed widths, which only native code has. |
| **Case** | A term of nested forms with one chosen form at the top ([Terms](../tests/assurance/Terms.hs)). It is evaluated for −3, 0, 1, 5 and 2⁶² − 1. A case counts only if its answers would change with that form's meaning. |
| **Program** | About 77 cases compiled together ([Batch](../tests/assurance/Batch.hs)). A trap inside a case is part of its answer, and is compared too. |
| **Mistake** | A sound case and the same case with one thing wrong ([Faults](../tests/assurance/Faults.hs), 33 kinds). The sound one must run. The other must be refused in the right words, on the right line, with no sound neighbour blamed. |

The forms cover integers past the machine word, floats, text, lists,
vectors, hash and sorted maps, options, results, records, sums, patterns,
closures, effects whose handler resumes, exits or performs an effect further
out, linear owners, checked preconditions, codecs, and an actor asked for an
answer or for the reason it ended. The mistakes cover each stage of checking:
effects, types, preconditions, missing arms, safety and linearity. The compiler
reports only the first stage that finds a mistake, so a program holds mistakes
of one stage.

## Where it runs

| Target | Push | Night |
| --- | --- | --- |
| Native code of this host | every form | 16 programs, and the widths |
| Sol | every shared form | 128 programs |
| Native with one optimization off or one setting changed, 14 of them | list and vector fusion off, an eighth of the forms | each with programs of its own |
| x86-64 under Rosetta, on an ARM Mac | an eighth | 5 programs |
| RV64 and RV32 images in QEMU | an eighth each, not the same eighth | 5 programs each |

A target that cannot run here is listed with its reason and never counted
as passed. Under CI, missing RISC-V tools are an error. No night repeats
another: run *r* has the shared cases from *r* × 128 × 77 on. A compile may
take 3 GB of memory and a quarter of an hour. One that needs more counts as a
failure, for a small program should not.

Before anything else the runner [tests itself](../tests/assurance/SelfTest.hs).
Eight answers are worked out by hand. Six kinds of defect planted in a
pretended target must each be noticed, laid to the right case and cut down
to one small test. A hang, a crash and a program that never started must
be told apart.

## Run or replay locally

Run from the repository root with GHC, the native build tools and the
matching Sol launcher on PATH. Choose a fresh output directory for each
run. Without `FPR_ASSURANCE_OUT` the check uses a temporary one.

```sh
make fpr
FPR_ASSURANCE_OUT=build/fixed sol tests/run.sol --only assurance
GITHUB_RUN_NUMBER=1209 FPR_ASSURANCE_OUT=build/nightly sol tests/run.sol --only assurance --nightly
```

One case again, on both hosts or on one target:

```sh
runghc -itests/assurance tests/assurance/Main.hs build/replay --case 213
runghc -itests/assurance tests/assurance/Main.hs build/replay-32 --case 213 --on rv32
```

Shared cases count from 0, those with fixed widths from 10,000,000 and the
mistakes from 20,000,000. A number stands for another program once a form
is added or changed, so replay in the same checkout.

## From failure to regression

The campaign runs to its end. Then the runner looks into the first three
programs that failed, for at most ten minutes. It finds the cases that fail
by themselves, replaces their parts by smaller terms for as long as they
fail in the same way, and runs what is left twice more. An unsteady failure
stays red and makes no test.

What it keeps is a standalone `.fpr` with its `.expected` or `.refused`
under `regressions/`. Review the source, then keep the pair with the fix:

```sh
./fpr sol tests/sol-checks/conformance.sol --fixtures build/failure/regressions
cp -n build/failure/regressions/* tests/conformance/
```

The [conformance suite](../tests/sol-checks/conformance.sol) finds the pair
from then on, whatever happens to the generator.

CI keeps the `semantic-properties` artifact for 14 days: `campaign.json`
(the targets, what ran and what did not), `results.tsv` (each case on each
target), and under `cases/` the programs, what each phase printed,
`coverage.tsv` (each form on each target) and `pairs.tsv` (which families
stood inside which).

## What it does not show

- The evaluator shares one reader of the semantics with the tests. Where the
  text is silent, the form is left out rather than its behaviour written down
  as right.
- A fault that needs an unlikely value is not found by a push. An older
  `Math.gcd` that gave up after 128 steps passes, because that takes numbers
  of about 66 digits; [its own test](../tests/shared/traversals.fpr) holds it.
- Text of floats, transcendental functions and records whose fields have
  effects are not generated. Schedules of several actors are
  [a check of their own](2026-12-25-ACTOR-SCENARIOS.md).
