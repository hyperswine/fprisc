# What a bad index does: decided and built

Intent: record the decision on N6, what was built for it, and the one part
that is not switched on yet. The options and the counts behind the choice
are in [the proposal](2026-12-25-INDEXING-PROPOSAL.md).

**Decided (the owner, 25 December 2026): option A.** An index that nothing
proves is a failed precondition like any other.

## What a program sees

- **A miss ends the actor that asked, never the program around it.** In the
  main actor that is exit code 1, as before.
- **The reason is in the words of every failed precondition,** and names the
  operation, the length and the index:
  `precondition violated: String.at requires (i >= 0 and i < 3), got i=5`.
  Sol says the same. The old words were
  `String.at: index out of range (5, length 3)`.
- **The reason does not name the function that asked,** which the reason of a
  declared precondition does (`(in f)`). See the cost below.
- **`fpr check` lists each index it could not prove,** with the other
  run-time checks: `initial -> String.at (i >= 0 and i < len s)`.
- **A program that expects misses asks with a lookup that answers `Option`:**
  `get` in `std/string` and `std/vector` are new; `std/list` had one.
- **The two experimental kernels no longer hide a mistake.**
  `Vector.Lin.Experimental.gather` answered 0 for an index outside its
  source, and `zipDiv` answered 0 for a divisor of 0. Both stop the actor now.

A list has no length without walking it, so `xs ! i` says
`precondition violated: (!) requires (i >= 0 and i < len xs), got i=3`.

## What it costs

Nothing: the code is what it was. Each operation already tested its own
index; only its words changed.

**Naming the function was built, measured and taken out.** The compiler put a
test where the index is used, so that the reason could end `(in f)`, as a
declared precondition's does. The operation still tests its index itself, so
that was a second test. On this Mac the time did not move (0.32 s against
0.32 s for 196 million reads). The instruction counts of
`tests/cases/kernel_costs.fpr` did:

| instructions for 10,000 steps | before | with the second test |
| --- | ---: | ---: |
| string scan, RV64 | 262,989 | 303,095 (+15%) |
| string scan, RV32 | 643,403 | 1,106,850 (+72%) |
| vector read, RV64 | 1,410,795 | 1,705,625 (+21%) |
| vector read, RV32 | 1,452,077 | 1,804,941 (+24%) |

It also hid the scan loop from the string-scan specialisation. The
`kernel-costs` check holds these numbers, and it is how this was found.

**The way to have both** is a read that does not test, used after the
compiler's own test or proof. No such read exists: today a proved index is
still tested by the operation. That would make a proved index cheaper than it
is now, and is separate work.

## Not switched on: the refusal in Builtin

Rule 3 of [semantics §7](2026-11-26-V1-SEMANTICS.md) says Builtin has no
run-time tier: what is not proved is refused. Under A that holds for an
index too. **It is not built, because the proposal undercounted.** It said
that Builtin's prelude held 32 unproved indexes and that no Builtin program
held one. The std modules that a Builtin program may import hold 107 more
(`string`, `json`, `jsondoc`, `parse`, `toml`, `wire`, `sha`, `glob`, `path`,
`ed25519`, and the Tang Nano SD and FAT drivers). Refusing them would stop
those modules compiling for Builtin.

What stands instead:

- **Builtin tests an unproved index at run time,** as it always has.
  `FPR_OPEN_INDEXES=1` lists them.
- **The count may only fall.** [std/open-indexes.tsv](../std/open-indexes.tsv)
  listed all 139, in 85 functions of the prelude and those modules (124 in 75
  since `string`, `path` and `glob` had their bounds stated), and the
  `open-indexes` check fails on a new one and on a row left too high.
- **A function with a time budget** reports an unproved index among the
  places it can stop, and is not refused for one, as before.

**The prelude's 32 were proved, and that was taken out too.** Stating the
bounds on 22 of its string loops (`i >= 0`, `n <= len s`) and reshaping three
brought the prelude to none, with the same answers on both hosts. It also made
every compile slower, because the prelude is part of every program:

| the smallest program, this Mac | prelude as it is | with the bounds stated |
| --- | ---: | ---: |
| compile time | 0.70 s | 0.98 s |
| compiler's allocation | 3.3 GB | 4.2 GB (+35% on the recorded baseline) |

The `compile-budget` check allows 10% and failed. Where the time goes is not
found: one stated bound alone costs nothing measurable, all 22 together cost
the 0.28 s, and the prover's shortest-path step, which was made cheaper here,
was not it. The prelude with the bounds is kept, outside the tree's files, as
the git object `refs/claude/prelude-stated-bounds` of the checkout it was
written in.

**To switch the refusal on:** find that cost, bring the file to no rows, then
make an open index a refusal where the tier is "proved only" (`refusals` in
`compiler/Precond.hs`; the status is `IndexTrap`).

## The cost, found (30 December 2026)

The price was not the proofs. A function with stated preconditions gets a
"checked entry" for a function value to enter through, and one more for each
number of arguments a partial application may hold. A string loop with bounds
on its second and third parameters carried three, each compiled like a small
function whether or not anything named it. Measured on forty such loops: about
36 MB of compiler allocation for a loop with no bounds, 56 MB with them, of
which the proof is about 1 MB.

The compiler now leaves out the partial-application entries that no rewritten
program names (`dropUnusedPartialEntries` in `compiler/Precond.hs`). With
that, the prelude with stated bounds costs a `hello` program 3.64 GB against
3.29 GB, which is +10.7%, down from +26%. It is still over the 10% that
`compile-budget` allows, so the prelude on `main` is unchanged and
`refs/claude/prelude-stated-bounds` still holds the other.

What is left of the price is the first entry (`$precond0.f`). It cannot be
dropped by the same test: exports, structure fields and operator resolution
choose it later by whether it exists. Dropping it for a function that only its
own module calls needs the compiler to know which functions those are, and
today the underscore is a convention only.

## Decided after it was built (Jasen, 25 December 2026)

- **1.0 ships as it is:** Builtin tests an unproved index at run time. The
  139 stay on the ledger, and proving them is not 1.0 work.
- **The facts that may refuse a program are frozen at 1.0.** A later prover
  may use more facts to drop a test, never to refuse
  ([semantics §7](2026-11-26-V1-SEMANTICS.md) lists them). No test holds a
  later prover to the list yet.

## Tests

- Conformance, both hosts: `precond-index-open` (the reasons, the actor that
  goes on, the `Option` lookups); `precond-index-facts` and
  `precond-index-refuted` hold the compile-time half.
- Unit: `tests/Preconditions.hs` (what is listed, and that no profile refuses
  yet).
- Checks: `open-indexes`; `kernel-costs` and `compile-budget`, which found the
  two costs above; `pvector` and `int-large-positions` hold the new
  words for vectors and for an index past 2^64.
