# Preconditions: offset reasoning, length atoms and earlier parameters (30 November 2026)

Kind: delivery record. Branch `precond/offsets-and-len` in fprisc, from main `c164801d`.
Steps 1 and 2 of the precondition plan in the
[original features gap report](2026-11-30-ORIGINAL-FEATURES-GAP-REPORT.md): the prover
had to get stronger before `len` atoms were useful, and `len` needed predicates that can
name another parameter.

A precondition can now say that an index is in range, and ordinary loops prove it:

```
at : (xs : List Int) -> (i : Int | i >= 0 and i < len xs) -> Int.
at xs i = case xs of
  x :: rest -> (case i == 0 of True -> x | False -> at rest (i - 1))
  | Nil -> 0.
```

The recursive call is proved statically (no check is emitted): `i >= 0` and `i != 0`
give `i - 1 >= 0`, and the `x :: rest` arm gives `len xs == len rest + 1`, so
`i < len xs` gives `i - 1 < len rest`. A caller that guards with
`i >= 0, i < listLen xs`, or binds `n = listLen xs` and tests `n > 0` before calling
`at xs (n - 1)`, is proved too. Any other call gets one run-time check that names the
caller:

```
precondition violated: at requires (i >= 0 and i < len xs), got i=5 (in main)
```

and `at xs (listLen xs)` does not compile: "requires (... i < len xs, given len xs),
which is false here" (rule 2 of [v1 semantics §7](2026-11-26-V1-SEMANTICS.md)).

## What changed

**Offset reasoning (`Precond.diffEntails`).** The old prover knew constant ranges for
single variables plus exact matches against known facts, so it could not prove
`i + 1 >= 0` from `i >= 0`, and every recursive `go (i + 1)` got a check. Facts and goals
are now also read as integer difference constraints (`x - y <= c`, `x <= c`,
`x >= c`) over variables and length atoms, closed by shortest paths. Difference
constraints are decidable, so the line between "proved" and "checked" stays predictable.
On integers, `x != c` beside a bound `x >= c` tightens it to `x >= c + 1`. A length is
never negative. Contradictory facts (dead code) prove nothing, so dead code is never
refused. Anything that is not a difference constraint (two same-signed terms, a
coefficient other than 1) still gets the old syntactic treatment.

**Only exact arithmetic.** `Int` is exact, but `I8`..`I128` may wrap, and for them
`k >= 0` does not prove `k + 1 >= 0`. Offset reasoning applies to an obligation only
when its arithmetic is known to be `Int`: the constrained parameter is declared `Int`,
an atom mentions a length, or every variable in it is an own parameter declared `Int`.
A new `preInts` table (declared-`Int` parameters per signature) is passed to
`applyPreconds` beside the precondition table, so a bind gets the same answer whether it
is rewritten in the merged program or in its own unit.

**Earlier parameters.** A value predicate may name an earlier parameter of the same
signature. The parser rewrites that name to a position marker `$argJ.name` (the AST keeps
no names for unconstrained parameters); the pass substitutes the J-th argument at a call,
the J-th pattern name in the function's own facts, and the J-th bound temporary in a
run-time check. Rendering prints the name. Later parameters and globals are refused, as
before. Only predicates that name an earlier parameter change shape (they were refused
until now), and `measure` conjuncts keep their names for Safety, so no existing contract
hash moves.

**Length atoms (Q11).** `len x` in a predicate lowers by the declared type of the
parameter it names: `listLen` for `List`, `strlen` for `String`. The run-time check is
then ordinary code, and code that guards with `listLen xs` or `strlen s` states the same
fact. Length facts come from:

- guards and `case` conditions spelled with `listLen` / `strlen`;
- a bind `n = listLen xs`;
- list arms on a variable: `Nil` (length 0), `_ :: r` (length `len r + 1`), `_ :: _`
  (at least 1), and a fallback arm after a `Nil` or `::` arm.

A locally rebound `listLen` or `strlen` is not the length: facts that spell it are not
added, and existing ones are dropped. A pattern that rebinds the list drops its facts.
`len` on a `Vector` is refused for now: a Vector is linear, and reading its length hands
it back, which a check at the call boundary cannot do yet.

## Tests

- `tests/Preconditions.hs` (`make unit-tests UNIT=Preconditions`): what is proved (the
  offset loop, recursion down a list, `listLen` guards, a length bind, a fallback arm),
  what stays a check because a proof would be unsound (a fact about another list, a local
  `listLen`, a rebinding pattern, `I32` arithmetic), what is refused (an index equal to the
  length), the validation messages, and that only predicates naming an earlier parameter
  change shape.
- `tests/conformance/precond-length-index`: the run-time behaviour, including the blamed
  check and its exit code.
- `tests/conformance/precond-length-refuted`: the compile-time refusal.

Results on this branch: the 52 unit-test suites pass; the push-tier Sol checks ran 38,
37 pass (std-golden, std-contracts, std-shared, commit-pin, conformance including both new
cases, stdcheck among them) and `trust:std/toml.fpr` stays a known failure. The other
failure, `compile-budget` (hello +22.5% allocation), was already in the working tree
before this change: hello allocates 2,258,436,448 bytes without it and 2,258,623,584 with
it (+0.008%). std-live and pos1 are 77% and 20% under their baselines, so the recorded
baseline needs attention separately.

## Not done here

- `require pred` in a body and refined type aliases (step 3 of the plan), and listing
  inserted checks in `fpr check` / `fpr build` (step 5).
- A check on a `List` length walks the list (`listLen` is linear time); a `String`
  length is constant. A proved obligation costs nothing.
- Facts on record fields, and `strlen s - i` measures for string parsers (the 29
  November sweep's blockers) need the measure checker to accept length atoms; not
  attempted.
- An existing bug, also in release 0.17.0: a precondition on a fixed-width parameter
  (`(k : I32 | k >= 0)`) fails to type-check its generated check, because the literal
  is an `Int`.
