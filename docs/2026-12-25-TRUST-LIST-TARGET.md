# The trust list: what it vouches for, and a target (25 December 2026)

**Decided (Jasen, 25 December 2026):**

- **Owner: Jasen.** Entry to the list and exit from it, and the prelude's
  marked functions, are theirs to approve.
- **Target: 3 entries at 1.0-rel,** down from 104. In what the list and the
  prelude vouch for, that is 66 marked functions and 4 contracts, down from
  166 and 4.

**Done the same day: the list has 3 entries.**

- `approvedLibraries` in `compiler/Safety.hs` is `std/list.fpr`,
  `std/live.fpr` and `std/vector.fpr`. They vouch for 8 marked functions (the
  live server's loops) and 4 `trusted pure` contracts (`parMap` and
  `parMapReduce`, twice).
- **The rule changed** from "every std module is listed" to "every entry has
  a row in `std/trust.tsv` that says what it vouches for and why". The
  `trust` check fails on an entry with no row and holds the three numbers.
- **The Prolog engine is no longer trusted.** `sol/lib/logic.sol` and
  `sol/lib/plparse.sol` keep their 100 marked functions, and
  `sol/examples/prolog.sol` marks the three of its own that call them
  (`runQ`, `runQs`, `runProgram`). The proposal below said two; the compiler
  asked for the third once the first two were marked.
- **`std/typedactor.fpr` left the list** with the other 98. Its one marked
  function already needed a marked caller.
- **No other program changed.** Of the 1,367 programs and scripts of this
  tree, the Prolog example was the only one the shorter list refused.
- **Another repository that calls `sol/lib/logic` or `sol/lib/plparse`**
  from an unmarked function is refused at its next compiler pin. None was
  found when the proposal searched.

The prelude is trusted without being listed, and still holds 58 marked
functions. Across both doors that is 66 and 4, down from 166 and 4.

The rest of this page is the proposal as it was written, with the counts
behind the number.

Kind: proposal for B6 of the
[pre-1.0 audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md). The
[goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) (§1.6) asks for two things
before 1.0-rel and invents neither: a published shrink target, and the name of
who owns entry and exit. This page gives the counts a target needs, suggests
one, and suggests the rules an owner would keep. **The number and the name are
still the owner's to give.** What is built is the count itself, held by a
check; the list is unchanged.

## What trust does

A function whose recursion the compiler cannot bound carries `unsafe` in its
signature, and a function that calls one must carry it too
([the safe/unsafe line](2026-08-25-SAFETY.md)). Trust stops that at a file's
edge:

1. A safe program may call a marked function of a trusted file and stay
   unmarked.
2. A function in a trusted file may itself call a marked function and stay
   unmarked.
3. Only a trusted file may declare `| trusted pure`, a purity that is believed
   and not checked.

Trust does not excuse recursion: a recursive function in a trusted file needs a
measure or the mark like any other (since
[11 December](2026-12-11-SAFETY-CHECKS-LIBRARIES.md)). And std does not use
the second effect: with trust switched off, every std module still passes
(`std-hidden-unsafe`, in the push tier).

Three doors give it, and the published pages name only the first:

| Door | Where | Size today |
|---|---|---|
| The list | `approvedLibraries` in [compiler/Safety.hs](../compiler/Safety.hs) | 104 files: 90 in `std/`, 14 in `sol/lib/` |
| The prelude | `core/prelude.fpr`, `core/builtin.fpr`, Sol's own in `sol-vm/Sol/Preamble.hs`; always trusted | 3 files |
| A platform's own list | `core/trusted-modules.txt` under the platform's root | none here; QOS has 15 entries |

## What it vouches for today

| Door | Files that hold something | Marked functions | `trusted pure` contracts |
|---|---|---|---|
| The list | 5 of 104 | 108 | 4 |
| The prelude | 3 of 3 | 58 | 0 |

The five files of the list:

| File | Holds | What it is |
|---|---|---|
| `sol/lib/logic.sol` | 51 marked | A Prolog engine. One example uses it, `sol/examples/prolog.sol`. |
| `sol/lib/plparse.sol` | 49 marked | The Prolog reader for that engine. The same example. |
| `std/live.fpr` | 8 marked | The live server's loops: the driver, a connection, a session and its reader. Each runs until its peer leaves. Two are public, `driver` and `reading`. With trust switched off, 13 programs of this repository are refused for calling them. |
| `std/list.fpr` | 2 contracts | `parMap` and `parMapReduce`: pure by result, run on worker actors. |
| `std/vector.fpr` | 2 contracts | The same two for a linear `Vector`. |

**The other 99 entries vouch for nothing.** They hold no marked function and no
contract. They are on the list because a check asks that every std module be
there. That rule dates from [15 October](archive/2026-10-15-SAFETY-ALLOW-LIST-REVIEW.md),
when std's loops were marked and a module off the list was refused in every
safe program. Since then the loops were given measures or built on the
prelude's schemes: std held 485 marked functions on 1 November, 213 on
7 December and 9 today. The list did not shrink with them: it held 106 files
on 17 October, 98 on 7 December and 104 today, and this branch added six of
those for the same bookkeeping reason.

Three more findings:

- **An entry is a blank cheque.** A marked function added to `std/option`,
  which holds none, is vouched for at once: a safe program that calls it is
  accepted with no change to the list. Tried on a scratch copy of std.
- **One marked function is not vouched for.** `TypedActor.unsafeFromInt` makes
  a handle on the caller's word, and the compiler marks its callers whether
  the file is trusted or not.
- **22 library files are off the list already** and nothing is refused: the
  six modules in the folders `std/txn/` and `std/tangnano20k/` (the check
  looks at `std/*.fpr` only), and 16 of the 30 files of `sol/lib/`. None
  holds a marked function.

## The same, tested

An experimental compiler that believes only the five files was built and
compared with the normal one over every `.fpr` and `.sol` file under `core`,
`examples`, `machine`, `sol`, `std`, `tests` and `tools`: 1,365 files, each
checked without being run (`fpr check`, `fpr sol --check`), each compiler with
a cache of its own.

| | Normal compiler | Believes five files |
|---|---|---|
| Accepted | 1,060 | 1,060 |
| Refused (most are meant to be, or are not whole programs) | 304 | 304 |
| Over the 120 s limit (`tests/edge/src/deep_parens.fpr`) | 1 | 1 |
| Files whose verdict differs | | 0 |
| Files whose output differs | | 2, by the compiler's own name in a message |

So the 99 other entries can leave the list and no program in this repository
is refused. The compiler in the tree is unchanged: the experiment was a
one-line filter on the list, built, copied aside and reverted.

The other direction was tried with the switch that exists
(`FPR_SAFETY_NO_TRUST=1`): the Prolog example is then refused at two of its
functions, `runQ` and `runProgram`.

## A suggested target

In what the list vouches for, with the files as a consequence:

| Step | Entries | Marked | Contracts | What it takes |
|---|---|---|---|---|
| Today | 104 | 108 | 4 | |
| 1. The list is what it vouches for | 5 | 108 | 4 | Delete 99 lines of the list. The rule "every std module is listed" becomes "every entry has a row that says why". No program changes. |
| 2. The Prolog engine leaves | 3 | 8 | 4 | Two functions of `sol/examples/prolog.sol` take the mark. Nothing else here uses the two libraries, and no other repository that was searched does. |
| 3. The live server's loops | 2 | 0 | 4 | Write the eight loops of `std/live` on `Sys.loop`, as `std/gameframe`, `std/poller` and `std/kvlog` write theirs. A rewrite of a server, so after the freeze, and only if the decision of 7 December (B5: safe wrappers over an unsafe core in `std/live`) is changed. |
| The floor under today's rules | 2 | 0 | 4 | The four `parMap` contracts are trust by definition. They leave only if the effect checker learns the rule, or if the contract moves to the prelude, which shrinks nothing. |

**Suggested: 3 entries at 1.0-rel (8 marked functions, 4 contracts), down from
104.** Steps 1 and 2 change no interface and can be done before the freeze.
Step 2 removes 100 of the 108 marked functions. Step 3 is a design question
that B5 has answered the other way, so it is listed and not suggested.

A target counted only in entries can be met by moving a function into the
prelude, which is trusted without being listed. So the count that should be
published is marked functions and contracts across both doors: 166 and 4
today, 66 and 4 after step 2, 58 and 4 after step 3.

## Suggested rules for the owner

- **One named person owns the list and the prelude's marked functions.**
  Jasen, since 25 December 2026.
- **Entry is a row.** A file comes to vouch for something, or for more, only
  with a row in [std/trust.tsv](../std/trust.tsv) that says what it is and why
  it is not proved, and with the owner's approval on that change. The check
  below fails until the row and the ceiling are changed, so entry cannot
  happen by accident.
- **Exit is automatic.** When a file's last marked function gets a measure,
  the check fails on the row left behind and asks for the ceiling to be
  lowered.
- **A platform owns its own list.** `core/trusted-modules.txt` belongs to the
  platform's repository. The 1.0 write-up should name it as a door, since
  §8 of the [semantics](2026-11-26-V1-SEMANTICS.md) names only
  `approvedLibraries`. By the same text count, 12 of the 14 files of QOS's
  list that exist hold no marked function either; that was not checked with
  QOS's compiler.

## What is built

- [std/trust.tsv](../std/trust.tsv): one row for each file that trust vouches
  for, through the list or the prelude, with the number of marked functions and
  contracts and the reason. Nine rows.
- [tests/sol-checks/trust.sol](../tests/sol-checks/trust.sol), in the push
  tier, now holds that file to the source. It keeps its old rule (every std
  module is on the list, every entry has a file) and adds:
  - a trusted file with marked functions or contracts that no row counts, or
    counts differently, fails;
  - a row with nothing behind it fails;
  - a blanket `unsafe module.` in a trusted file fails;
  - more behind the list than today (5 entries, 108 marked, 4 contracts) fails,
    and less asks for the number to be lowered.

  The ceilings are today's state, not the target. It reads source text, as the
  compiler's mark is text. Seventeen planted changes each give the intended
  result.

So from today a new `unsafe` function in std is a failing check and a line in
a file, where before it was nothing.

## Left for the owner

1. The target: **decided, 3 entries** (above).
2. The owner's name: **decided, Jasen.**
3. Whether to cut the list to five now (step 1): **decided and done.**
4. Whether the Prolog engine stays a trusted library (step 2): **decided, it
   does not; done.**
