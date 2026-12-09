# Refined results (9 December 2026)

Kind: delivery record for [the `Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md)
A5 (decided A10.4): a refined type as a function's result is a postcondition.

## What a program can say now

```fpr
Pos = Refine (n : Int | n > 0).
Nat = Refine (n : Int | n >= 0).

succN : Nat -> Pos.
succN n = n + 1.
```

The result type was refused before ("a refined type can only be a
parameter's type"). Now:

- **Each return is settled where it happens,** with the facts of its own
  arm: the function's preconditions, its guards (including earlier clauses'
  guards, negated), case arms and binds. It has the same three outcomes as a
  precondition at a call:
  - **proved:** no code. `succN` above is proved from `n >= 0`, and a
    literal return like `1` is proved by itself.
  - **refused:** a return the facts prove outside the type does not compile:
    `f: the result type ensures (result > 0), which is false at this return`.
  - **checked:** one run-time check that blames the function itself, not
    its caller:
    `postcondition violated: raw ensures result > 0, got result=0`.
- **A tail call to the function itself is not re-checked.** Its value was
  settled where that inner call returned. The call stays a tail call, so a
  recursive function with a refined result runs in constant stack.
- **A bound result is a fact at the call site.** After `k = succN x`, the
  prover knows `k > 0`, so `double k` (which needs a `Pos`) costs nothing.
- **The same in Sol:** the pass is shared, and `tests/sol-checks/sol-preconds.sol`
  checks the refusal, the run-time check and a call-site proof.

## How

`Precond.expandRefined` gives the signature the result's base type and
carries the predicate, over `$result`, as a reserved signature entry
(`$ensures`, beside `$unsafe` and `$work`). `applyPreconds` rewrites each tail
of each clause body to `$result = e; <settle>; $result` and settles it with the
existing prover. A bind of a saturated call to such a function adds the
predicate, about the bound name, to the facts.

## Not yet

- **A call nested in an argument** (`double (succN x)`) gets no fact from the
  callee's postcondition: the argument is checked by `double`'s precondition
  as before. Bind the result to use the fact.
- **The prover's fragment is unchanged.** It reasons about differences
  (`x - y <= c`), so `0 - n` for `n < 0` is not proved non-negative and stays
  a run-time check.
- **Raw results.** Keeping a bounded result unboxed (A0) is the code
  generator's next step. This change only makes the bound a checked fact.
- **Fields (A4):** constructor fields landed separately ([refined fields](2026-12-09-REFINED-FIELDS.md)); record fields are still refused.

## Tests

- `tests/Preconditions.hs`: each outcome, arm facts, the self tail call,
  the call-site fact, partial application, and the blame text.
- `tests/conformance/precond-refined-result.fpr` (runs, ends in the blamed
  check, exit 1) and `precond-refined-result-refuted.fpr` (refused).
- `tests/sol-checks/sol-preconds.sol`: the same in Sol.
