# Proved predicates become facts (F1)

1 December 2026. Stage F1 of
[facts to the optimizer](2026-12-01-FACTS-TO-THE-OPTIMIZER.md). The owner
accepted the `$assume` decision: a predicate the precondition pass knows is
left for the code generator, emits no code, and is trusted in an ordinary
build. A build with `FPR_ASSUME_CHECK=1` keeps each one as a test that stops
the program.

## What an assumption is

There is no new primitive. An assumption is a test whose failing arm is a
dead arm:

```
case n > 0 of True -> body | _ -> <dead arm "assumption violated: n > 0 (in half)">
```

- `Precond.assumeAtoms` writes it in the surface program as
  `error` applied to a string of two adjacent literal segments. The parser
  merges adjacent text, so no source program contains that form.
- Both desugarers (`Frontend/Desugar.hs`, `Frontend/Desugar/Typed.hs`) read
  the form as Core's `CErr` and typed Core's `Fail`, with the text
  `Core.Syntax.assumptionText` gives it. Only the compiler writes a `CErr`,
  so `Core.Syntax.isAssumption` cannot be satisfied from source.
- Every pass between sees a test and a dead arm, both of which it already
  handles. Nothing in the surface checkers, the typed pipeline, either
  lowering or the IR learned a new construct.

## Where one is left

`Precond.applyPreconds` leaves assumptions when `piAssume` is set (the
native compile sets it; Sol and the checks that read the rewritten program
do not):

- **At the entry of a function**, one per conjunct of its own preconditions,
  in each clause whose parameter is a plain name. Every caller has proved or
  checked them: a direct call is settled at its site, and a function value
  enters through its `$precond` entry, which checks and then calls.
- **In place of a proved `require`**, where `Unit` was written before.

Only a conjunct the generated code can state without a call is assumed:
comparisons of variables, literals and their sums and differences. A length
(`listLen xs` walks the list) stays with the prover.

Two places the proposal named are not separate sites:

- **After a run-time check.** The check is a real comparison, and the range
  pass already reads the passing edge.
- **At a proved `/` or `%`.** The pass runs before inference, so it cannot
  write a zero of the divisor's type. The proof came from a guard (a real
  comparison) or from a precondition (now an entry assumption), and the range
  pass now keeps "not zero" as a fact from either.

## What the code generator does with one

`Codegen.Simplify` has a pass `assume-facts`, after the first clean-up passes
and before any pass that looks at the shape of a loop. For a function with an
assumption it:

1. runs the range pass (`Codegen.Interval.discharge`), which reads the edge
   to the passing arm as a fact like any dominating comparison;
2. takes each assumption's test as true, drops the dead arm, and joins the
   passing arm to the block that tested (`trustAssumptions`);
3. drops an exact comparison nothing reads any more, with its slow path
   (`dropDeadComparisons`, which the ordinary `discharge-proven-checks` pass
   now runs too).

After the pass the function has the blocks it has without assumptions, so
the later passes see the same loops.

The range pass learned what it needed to use facts about exact `Int`
values, for every function and not only assumed ones:

- **A tagged literal is that literal**, and **an exact step is a fact**:
  `v = x + k` on exact Ints never wraps, so `v - x = k` holds as written.
- **Bounded exact operations run on raw words.** A tagged Int may be a big
  integer and has no range of its own. When facts bound both operands of an
  exact `+ - * /` inside the small-Int range and prove the result stays
  there, the operation becomes untag, an unchecked raw operation, and tag: no
  tag test, no overflow test, no slow path. An exact comparison of two such
  values becomes a raw comparison.
- **An inequality with zero is a fact.** `d != 0` on a dominating edge marks
  `d` as not zero in the blocks that edge dominates, for the division proof
  and for a repeated test. Structural equality with a literal Int is
  equality of Ints.

One bound does not make a small Int. `above : (n : Int | n > 0)` keeps its
exact subtraction, because `n` may be `2^70`.

## What else had to know

- **Cost.** An assumption emits no code, so it has no cost. The cost
  analysis prices the program through `Core.Syntax.withoutAssumptions`.
  Without this every declared `work` bound on a function with a precondition
  was exceeded by the tests.
- **Inlining.** The typed inliner weighs the passing arm alone
  (`Core.Typed.Syntax.assumedArm`). Without this a small function with two
  preconditions went over the weight limit and was no longer inlined.
- **The unit cache.** `FPR_NO_ASSUME=1` and `FPR_ASSUME_CHECK=1` are in the
  cache tag; `codegenRev` is 265.

## The three modes

| Mode | Precondition pass | Simplifier |
|---|---|---|
| default | leaves assumptions | reads them as facts, then they emit nothing |
| `FPR_NO_ASSUME=1` | leaves none | as before this stage |
| `FPR_ASSUME_CHECK=1` | leaves assumptions | keeps each as a test and a trap with its text |

The check mode is how "a fact must only be assumed where the check really
ran" is tested: the whole Sol suite runs in it, and a false assumption
anywhere would stop a program with `assumption violated: ...`. The IR
evaluator has the same property without a flag: the lowered program still
holds the test, so a false assumption stops an evaluation
(`tests/Interval.hs`).

## Measured

The [decline census](2026-12-01-DECLINE-CENSUS.md) over the 23-program
corpus, re-recorded in `bench/decline-census.tsv`:

| Row | Before | After |
|---|---|---|
| Int arithmetic out of line | 4,337 | 4,276 |
| comparison out of line | 1,630 | 1,618 |

Every other row is unchanged, including inlines applied and declined, so
the assumptions did not move any optimizer decision.

A census run with `FPR_NO_ASSUME=1` gives the same two numbers. On this
corpus the whole gain comes from the range pass's new handling of exact
Ints, and the assumptions add nothing yet: the corpus's preconditions are
one-sided (`n > 0`) or bound an index by a length, and neither gives a
small-Int range. A function with a two-sided precondition does change:
`clamp : (i : Int | i >= 0 and i < 100)` with body `i + 1` compiles to
untag, add, tag, where it was a tag test, an overflow test and a slow-path
call.

Compile cost: the `compile-budget` check (already red on macOS) reports
hello at +25.9% allocation against its baseline, where it was +23.1% before
this stage.

## Checks

- `tests/Interval.hs`: assumed programs lowered from Core. A bounded exact
  add is one raw add; one bound keeps the exact operation (and answers
  `2^70 - 1`); a bounded quotient by a divisor known not to be zero is a raw
  division; a repeated test against zero is decided; a real check keeps its
  test and its dead arm; the same answers before and after, with and without
  the range pass; the lowered program and the check mode stop on a false
  assumption.
- `tests/Preconditions.hs`: where the pass leaves an assumption and where it
  must not (a length, a parameter that is not a plain name, an unproved
  `require`, a local binding named `error`).
- `tests/conformance/precond-assumed-facts.fpr`: bounds at their ends, a big
  integer through a one-sided precondition, negative divisors, a proved
  `require`, and function values that still enter through their check (the
  last call panics with `precondition violated`).
- `tests/sol-checks/assume-facts.sol` (check `assume-facts`): four
  precondition programs run in the three modes with the same output and exit
  code, and no run stops on an assumption.

## Not in this stage

- **An unchecked caller from outside the program.** A function exported to
  code the precondition pass never saw (a foreign caller of an FP-RISC
  symbol) was never checked, and the prover already used its preconditions
  to discharge checks inside it. The assumption extends that same trust to
  the range pass. The check mode is the tool for such a boundary.
- **Facts do not outlive the pass.** The raw-Int loop copies
  (`Codegen.RawInts`) are made after `assume-facts`, so a copy does not see
  an assumption. F2 puts the range on the typed binder, where it survives.
- **What the proposal listed to let go** (the `i >= 0` test in
  `Codegen/StringScan.hs`, the predicate re-reading in `StdBridge.hs` and
  `Compiler/Compile/Cost.hs`) is still there.
- **Lengths.** `i < len xs` is not assumed, because stating it calls
  `listLen`. A string's length is a pure operation and could be stated.
