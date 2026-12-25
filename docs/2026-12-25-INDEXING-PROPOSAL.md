# What a bad index does: a proposal

25 December 2026. **Decided the same day: option A**, built as
[the decision page](2026-12-25-INDEXING-DECISION.md) says; the second question below (freezing
the list of facts) was answered yes the same day. The compile-time half of N6 is built. This page is
about the other half, which nobody had defined.

**Decided 15 December:** an index that is provably out of range is refused at compile time.
Any other is guarded at run time, and the guard "raises a runtime error rather than
trapping". **Left open:** what "runtime error" means for a program, and what counts as
provable.

## What is built

`xs ! i`, `String.at s i`, `Vector.get i v` and `Vector.set i x v` need `i >= 0 and i < len`.
The compiler settles that as it settles every precondition:

| The facts on the way to the index | Result |
| --- | --- |
| put it in range | nothing is checked at run time |
| put it outside | refused: `in at: String.at requires (i >= 0 and i < len s, given i), which is false here` |
| do not say | checked at run time |

The facts are the tests on the way there (`if`, guards, the arms of a `case`, the left side
of `and` and `or`), the function's own preconditions, and lengths that are known or kept under
a name ([what the prover knows](2026-12-24-PROVED-PRECONDITIONS.md)).

**How often that helps.** This repo and nine others hold 478 operations that take one index
(465 are `String.at`):

| Of 478 | |
| --- | ---: |
| proved in range, so no test at run time | 100 |
| only `i >= 0` is missing | 78 |
| only the upper bound is missing | 71 |
| both are missing | 214 |
| the index is an expression the prover does not read, such as `i % n` | 15 |

Most of the open ones are loops over a string whose counter has no `i >= 0` in its signature.
On a list of 385 of these places, the prover showed 46 before this work and 96 after it. An
index into a linear vector (17 more) is always checked.

## What a miss does today

- **In the main actor** the program prints `[ERR] String.at: index out of range (5, length 3)`
  and ends with exit code 1.
- **In any other actor** that actor ends. Whoever waits for it gets
  `Err "dead actor: String.at: index out of range (5, length 3)"`, and the program goes on.
- **Sol** does the same, in the same words.
- **The text does not name the function that was reading.** Every other failed precondition
  does: `precondition violated: need requires (n > 0), got n=0 (in half)`.

## Three meanings of "runtime error"

**A. A failed precondition, like all the others (recommended).** Rules 1 to 4 of
[semantics §7](2026-11-26-V1-SEMANTICS.md) then hold for an index too. A miss ends the actor
that asked, never the program around it, and the reason can be read by whoever waits. Code
that wants to go on runs the work through `T.aside`, which answers `Err reason` and costs
about 0.4 microseconds. Code that expects misses asks with a function that answers `Option`.

**B. An answer that must be looked at.** `xs ! i` becomes an `Option`, and the compiler makes
every caller handle `None`. Nothing can stop a program at an index. All 478 places change,
also the 100 that cannot miss. A read costs more, but takes no memory:

| Instructions for one step of a loop | plain | answers `Option` |
| --- | --- | --- |
| `String.at`, RV64 | 26 | 29 |
| `String.at`, RV32 | 64 | 96 |
| `Vector.get`, RV64 | 141 | 169 |
| `Vector.get`, RV32 | 145 | 180 |

**C. An error the same actor can catch.** This needs a way to unwind a running function, and a
rule for the linear values it still holds. §7 leaves that rule open for all failures. It is
a language feature of its own, much larger than indexing.

**Why A.** It is one rule for `/`, shifts, contracts and indexes. It is what the programs here
already rely on. B asks every reader to handle a case that the code just excluded, and people
answer such a case with `None -> 0`, which hides the mistake. C can still be added later.

## What A changes

1. The reason names the function, the index and the length:
   `precondition violated: String.at requires (i >= 0 and i < 3), got i=5 (in initial)`.
2. The compiler lists the indexes that it could not prove, as it does for other preconditions.
3. Builtin, and functions with a time budget, refuse an unproved index. No Builtin program in
   any repo here has one. Builtin's own prelude has 32, in 17 functions, which must state or
   test their index first. **Correction, 25 Dec:** this undercounted. The std modules that a
   Builtin program may import hold 107 more, so this point is not switched on
   ([decision](2026-12-25-INDEXING-DECISION.md)).
4. A function that answers `Option` stands beside each operation. `std/list` has `get`;
   `String` and `Vector` have none.
5. Two experimental kernels stop hiding mistakes: `gather` answers 0 for a bad index, and
   `zipDiv` 0 for a divisor of 0.

## What counts as provable

Two proposals, for every precondition and not only for an index:

- **Refuse only what is false wherever it is reached.** That is rule 2, and how it is built.
- **List in the specification which facts may refuse a program, and freeze that list at 1.0.**
  A later prover may use more facts to drop checks, but not to refuse. Otherwise a program that
  compiles with 1.0 might not compile with 1.1.

## The question

A, B or C? And may the list of facts be frozen as described?
