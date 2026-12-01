# The decline census (F0)

1 December 2026. Stage F0 of
[facts to the optimizer](2026-12-01-FACTS-TO-THE-OPTIMIZER.md): one table of
what the compiler applied, declined and left to the runtime, over a fixed
corpus, recorded so that a change shows as a difference.

## What it is

`tests/sol-checks/decline-census.sol` (check `decline-census`) compiles the 23
programs of the proposal's corpus cold (the 8 of `tests/bench/clbg`, the 14 of
`tests/bench/apps` and `examples/logbook.fpr`) with `--remarks=json`,
`FPR_RECEIVE_NOTES=1` and `FPR_PRECOND_NOTES=1`, and prints a table of five
sections:

| Section | Counted | How |
|---|---|---|
| `remarks` | inlining, callback specialization, fusion and region remarks, with the count inside a recursive group and inside a receive loop | distinct remark lines |
| `regions` | declined region placements, by the reason given | distinct notes |
| `precond` | obligations, discharged, checked at run time, builtin traps | plain sum over the programs |
| `typed` | typed lowering classes: `typed`, `direct`, `worker`, `optimized`, ... | each unit once, every root |
| `runtime` | static branch sites to runtime entries left in the assembly | each unit once, every root |

std is compiled into every program, so every section but `precond` counts a
site once.

The table is recorded in `bench/decline-census.tsv`, with the platform and
the number of programs on its first line. The check compares a run with the
record when both are from the same platform and prints the rows that left
and came. It never fails on a number, only when a program does not compile.
`FPR_CENSUS_RECORD=1` writes the record; `FPR_CENSUS_WORK=DIR` tallies the
compiles an earlier run left in `DIR`.

## Against the proposal

The record of this commit (arm64 macOS) gives the proposal's figures: 3,733
inlines applied and 3,004 declined (1,655 recursive, 1,348 over weight, 1
arity); 358 callbacks specialized and 1,035 left generic (692, 317, 26); 407
precondition obligations, 230 discharged, 2 checked at run time, 175 builtin
traps; region declines 96, 56 and 31 for list builder state, TRMC entries and
recursion. Two figures differ slightly: generic calls left inside a recursive
group are 444 here against 436, and the "state is unbounded" region group is
117 against "about 98", which the proposal counted per function and this
table counts per distinct note.

## The silent points

F0 asked for `--remarks` to reach the decision points that say nothing. This
change does not extend `--remarks`. Three of the five points named are
counted from the emitted assembly instead, in the `runtime` section, which
needed no change to the compiler:

- generic apply left in lowering: branches to `fpr_apply*`;
- exact-Int operations on the slow path and overflow checks kept: branches to
  the out-of-line `+ - * / %` and comparison primitives;
- with them: out-of-line vector element reads and writes, string
  concatenation, stack growth, fuel, the allocation slow path and panics.

These are static sites on one target, so the record of another platform
differs in this section. Reuse and TRMC refusals are not counted: they have
no note to read, and giving them remarks is left to the stage that changes
them (F3).

## Reading it

The counts are sites, not executions. The `in recursive group` and `in
receive loop` columns are the nearest the table comes to weight. A stage that
claims to remove slow paths should move a `runtime` row, and one that claims
to specialize more should move a `remarks` row from declined to applied.
