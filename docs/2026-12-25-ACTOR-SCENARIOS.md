# Actors held against a model

25 December 2026 · Stage A3 of the [assurance proposal](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md)

Two actors that talk to each other have many right outcomes, so there is no
one answer to compare with. This check has a model of the actor contract:
[ActorModel](../tests/assurance/ActorModel.hs), written from
[section 10 of the semantics](2026-11-26-V1-SEMANTICS.md) and the comments of
`std/typedactor`, and not from the runtime. It plays small scripts with many
different schedules and asks the model about each outcome: is this allowed?

What single programs compute is the [semantic property tests](2026-12-24-SEMANTIC-PROPERTIES.md)'
question.

## A scenario

Two to ten actors, each with a script. After every step an actor says what it
saw, and in the end how each one ended is noted, or that it still waits.

```haskell
Scenario
  [ Part 0 [Serve]                                        -- answers until it is told to finish
  , Part 0 [Call (Until 2) 0 [Pass 2] 1, Finish 0]        -- asks actor 0, which passes it on to 2
  , Part 8 [Take (Within 20), Answer] ]                   -- a mailbox for 8 messages a sender
```

The steps are those of [play.fpr](../tests/assurance/actors/play.fpr): send,
fill a mailbox, receive from anybody or from one (for ever, now, until a
deadline), all the ways to call, answer now or later, pass a request on, have it
answered aside, stop somebody or oneself, fail, wait for an end, compact the heap.
Every message has a number of its own and a list that the number decides, so a
lost, doubled, mistaken or damaged one is noticed.

| Kind | |
| --- | --- |
| Free | anybody does anything |
| Service | some answer requests, the others ask |
| Crowd | eight to ten actors, more senders than a mailbox has queues of their own |
| Full | more messages than there is room for |
| Endings | actors that stop each other, fail, and wait for each other's end |

`tests/assurance/actors/corpus` holds the scenarios behind each fault found so
far. They are played first, everywhere.

## Who plays

| Player | Schedules |
| --- | --- |
| `one` | One core, and nothing left to chance: who runs next, for how long, when the clock moves. All of it comes from the run's number, so a run can be had again. The clock is virtual: waiting takes no time. |
| `shaken` | Four cores that race each other. Slices and priorities are drawn, half of the actors start on another core than their parent's, a core pauses now and then where it is about to meet another, and the clock goes twenty times as fast. |
| `plain` | Four cores and the runtime as it ships. |
| `sol` | Sol's own threads. |
| `rv32`, `rv64` | A board with one core in QEMU, as `one`. At night also with two, as `shaken`. |

The schedules are chosen in [schedule.c](../tests/assurance/actors/schedule.c),
through hooks that only a build with `-DFPR_SCHED_PROBE` has
(`runtime/sched_probe.h`). Ordinary builds have the same instructions as before.

A push plays 17 blocks of 100 scenarios 60 times each on `one`, and some of each
kind on the others: about 125,000 runs in a minute. A night plays about two
million, with numbers no other night has.

## Is the judge right?

Before it judges anything, the check tests its judge
([ActorSelfTest](../tests/assurance/ActorSelfTest.hs)):

- 15 small scenarios with every outcome worked out by hand.
- Scenarios small enough to count **every** outcome: the judge must accept each,
  and refuse each that is changed in one word and is none of them. While it was
  written, that comparison covered more than 20,000 scenarios. It found eight
  mistakes in the judge, and one place where the model allowed too much.
- Of the outcomes that may come in such scenarios on one core, the share that did
  come is printed. Less than half is an error: then the schedules are too tame.

At night twelve faults are put into copies of the library and the runtime, one
each, most of them faults that were really there. The corpus must find every one.
`--planted` does only that, in about four minutes. Two of them show in 5% to 15% of
the runs on racing cores, and hardly ever without the pauses.

When the judge gives up on an outcome (a search of too many steps), that counts as
undecided, never as right. More than one in a hundred is an error.

## What it found

The faults of 0.24.0 are on the [page of faults](2026-12-25-FAULTS-FOUND.md).

One more was made while those were repaired, and the third night found it: an actor
that was stopped, and then failed because nothing reached it any more, was reported
with that failure. It showed in 2 of 2.25 million runs, and in 1 of 7 once a scenario
was made for it. The second night had reported a mistake of the model: it did not say
that a stopped actor on another core still runs for a moment and hears nothing.

## Run it, or one run again

```sh
FPR_ASSURANCE_OUT=build/assurance sol tests/run.sol --only assurance-actors
GITHUB_RUN_NUMBER=1209 sol tests/run.sol --only assurance-actors --nightly
```

What fails is made smaller for as long as it fails, and kept as a file like the
corpus's, with the player, the run's number and a digest of its schedule. That file
plays the same run again, says so when the schedule is another one now, and then
plays many more on every player:

```sh
runghc -itests/assurance tests/assurance/Actors.hs build/replay --again FAILURE.txt
```

Put the file into the corpus with the fix, with a line that says what went wrong, and
write a [conformance case](../tests/sol-checks/conformance.sol) for the contract.

## What it does not show

- It compares with one reading of the contract. Where the text was silent, a
  choice was made and written down in section 10.
- With several cores the outcome is judged but the run cannot be had again. Only its
  scenario can, many times.
- Actors of `std/actor`'s untyped requests, supervisors, linear and shared messages,
  and QOS's processes are not in the scripts. The refusals of a mistyped message or a
  forgotten reply are held by the conformance cases `reply-*` and `typed-actor-*`.
