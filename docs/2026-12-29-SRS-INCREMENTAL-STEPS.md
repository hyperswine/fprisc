# SRS: a step costs what its rules write

Date: 29 December 2026. Kind: change record with measurements, on top of
`1ccf3f41`. It builds two parts of
[Faster SRS simulations](2026-12-26-SRS-SIMULATION-OPTIMIZATIONS-PROPOSAL.md):
a check of the engine against an independent one, and updates that touch only
what changed. The [guide](2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md) stays
the contract, and the answers for a model are the same as before.

## What changes for a model

- A step or an observation costs what its rules write. It used to cost the
  size of the whole state.
- `fpr srs` uses the reference matcher. It used to run the rules on the Sol VM,
  which is still there as `--engine vm` and was slower on every model large
  enough to time.
- `--work` counts fewer nodes, because fewer are visited. A run that ended with
  `normalization work limit` may now finish. No run that finished can now stop.
- `fpr srs run` needs no more memory for a longer run.

No model in the repository needed this: each finishes in under 0.1 s before and
after. It matters for a state that is a large list of things, of which each
step changes a few.

## What was slow

After every transition the engine normalized the whole new state again, and for
every observation the whole state with the predicate's name on the end. In a
world of 1,000 entities that is thousands of nodes to change one.

The VM matcher also turns the term into VM values for the rules it tries and
turns the result back. An equation that walks a list is applied once per
element, to the rest of the list, so the conversion alone grows with the square
of the length.

`run` prints only the last state, but it kept every state until the end. On the
VM, each symbol's name also gained a layer of unfinished work at every step.

## Why the answers are the same

The rule's variables stand for parts of a state that is already in normal form.
An equation looks only at the term it matches, never at what surrounds it, so
these parts stay normal wherever the rule puts them. Only the nodes that the
right side writes can be something to reduce. The engine already relied on this
after an equation. It now does so after a transition, and for the one name that
an observation appends.

A part that a rule copies still pays for all of its nodes. Without that, a rule
that doubles its state would build an exponential term within any budget.

That is an argument about the engine, so it is checked by one that does not use
it. [tests/SRSDifferential.hs](../tests/SRSDifferential.hs) holds a second
engine, written from the guide, that normalizes everything from the start each
time. It compares both matchers with it on 1,500 generated models and on every
model in `examples/srs` and `models`: normal forms, edges in order,
observations, the numbered graph, a run, a sampled trace, the exact reduction
limit, and the kind of failure that ends each. It takes about 5 seconds and
prints a difference as a model file to run. `SRS_MODELS=30000` tried that many
once, without a difference.

To see whether the tests would notice a mistake, 18 faults were put into the
engine one at a time. The new suite noticed 15, of which four pass the older
tests: a name the observation appends that is not rewritten, two edges to the
same state merged into one, a reduction limit off by one, and a VM matcher that
ignores a symbol's name. The other three leave the answers right and the cost or
the default wrong. [tests/SRS.hs](../tests/SRS.hs) now notices those.

## Measurements

The whole command on an Apple M4, best of five, before and after. Starting `fpr`
takes 0.02 s and 81 MB of it. Budgets were raised so that none decided.

| Model | `--engine ref` | `--engine vm` |
| --- | ---: | ---: |
| Each step changes one of 1,000 entities, 1,001 steps | 1.13 s → 0.02 s | 1.89 s → 0.55 s |
| A counter ticks beside 1,000 entities, 2,121 steps | 1.87 s → 0.02 s | 4.94 s → 1.16 s |
| The same, peak memory | 1,671 MB → 81 MB | 1,727 MB → 95 MB |
| Each step changes all of 1,000 timers, 51 steps | 0.28 s → 0.12 s | over 20 s → over 20 s |
| Check of eight processes, 6,561 states, 52,488 edges | 0.24 s → 0.23 s | 0.29 s → 0.28 s |
| The checkout example | 0.02 s → 0.02 s | 0.02 s → 0.02 s |

The first two models are

```text
(E idle C)::Es Done run --> Es ((E busy (C - 1))::Done) run. [step]

World s(N) M go --> World N M go. [tick]
World z s(M) go --> World 100 M go. [again]
```

The 36 models written so far, here and in five other repositories, give the same
output and exit status from both builds and both engines for `check`, `run` and
a seeded trace.

## What is left

- Nothing here reduces the number of states. A check whose graph is large
  because many processes interleave takes as long as before.
- The other parts of the proposal are not built: one shared lookup for all
  rules, packed numbers, and native code. In trial versions, which are not in
  the repository, a shared lookup took a model with 20 equations from 0.022 s to
  0.005 s and one with 200 from 0.198 s to 0.006 s. No model written so far has
  more than 34 equations or 23 transitions.
- The VM matcher still converts a term for every call.
- A counterexample is replayed with the reference matcher. That used to be a
  second matcher by default, and is now the one that explored the graph.
  `fpr srs check MODEL --engine vm` explores with the other. The suite above
  compares the two whenever the unit tests run.
