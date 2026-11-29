# Preconditions: `require`, refined aliases, fixed widths and `fpr check` listings (30 November 2026)

Kind: delivery record. Branch `precond/require` in fprisc, from main `63aa67e5` (the
[offsets and `len` record](2026-11-30-PRECONDITION-OFFSETS-AND-LEN.md)). Steps 3 and 5 of
the precondition plan in the [gap report](2026-11-30-ORIGINAL-FEATURES-GAP-REPORT.md),
plus the fixed-width bug found during steps 1 and 2.

## Fixed-width preconditions

`(k : I32 | k >= 0)` did not compile, in release 0.17.0 too: integer literals are `Int`,
so the generated check `k >= 0` compared an `I32` with an `Int`. Only `I32` and `I64`
exist as fixed-width integer types with arithmetic today (`I8`, `I16`, `I128` are
decided in core spec Q9 but not built).

- A literal in a predicate on an `I32` or `I64` parameter is now that width's constant
  (`I32.trunc 0`, the spelling code already uses). A literal outside the width's range
  is refused: "the literal 3000000000 does not fit I32 (-2147483648 .. 2147483647)".
- The prover reads `I32.trunc k` (k in range) as the constant k, so a guard
  `k >= I32.trunc 0` proves the precondition.
- `len` is an `Int`, so a fixed-width predicate that mentions it is refused.
- **A soundness hole in the old prover is closed.** Constant evaluation ran in exact
  integers, so from `k == 2147483647` it computed `k + 1` as `2147483648` and drew
  conclusions an `I32` (which wraps) does not support. Arithmetic is now evaluated in
  the range of the parameter's type and gives up when a step leaves it; a fact whose
  type is unknown is evaluated in `I32`'s range, which no integer type with arithmetic
  exceeds without wrapping. `Int` stays exact.

The parameter types travel as `PreInts`, now a numeric domain per parameter (`DInt`,
`DWidth`, `DOther`) instead of an `Int` flag.

## `require`

```
total n x =
  _ = require (n > 0) "n must be positive";
  scale n x + scale (n + 1) x.
```

`require cond`, optionally with a message, is the placeable form of a precondition:

- proved from the facts at that point, it is `Unit` and emits nothing;
- decidably false, the unit is refused: "f: require (n < 3) is false here";
- otherwise it is one run-time check that names the caller (and appends the message):
  `requirement violated: n > 0 (in total): n must be positive`.

As a block statement, its condition is a fact for the rest of the block in every case,
so both `scale` calls above are proved. Elsewhere it is just the check. A local binding
named `require` shadows the builtin; a top-level definition named `require` is refused.
Conditions outside the decidable fragment are always checked (shown as "condition").

## Refined aliases

```
Pos = Type (n : Int | n > 0).
double : Pos -> Int.
bounded : (n : Pos | n < 100) -> Int.   -- n > 0 and n < 100
```

A refined alias is a new top-level form (`TRefine`). Wherever it is a parameter's type,
the parameter takes the base type and the alias's predicate, conjoined with the
parameter's own; `Precond.expandRefined` does this inside `expandU`, so every list the
compiler reads downstream (prelude, root, units, the merged program) sees an ordinary
contract, and the Sol VM pipeline expands the same way. The module loader qualifies and
exports aliases like other definitions, so `U.Pos` from another module works.

An alias anywhere else (a result, a record field, a constructor field, a type argument
such as `List Pos`, or the base of another alias) would not be checked by anything, so it
is refused: "the refined type Pos is used as the result of f: a refined type can only be
a parameter's type". Module hashes come from `show`, so the new form does not move any
existing hash.

## `fpr check` lists run-time checks

`fpr compile --check-only` prints one `precond: runtime check:` line per check inserted in
the file's own code, and `fpr check` lists them under each file that passes:

```
fpr check: req.fpr: 2 run-time precondition checks
    total: require (n > 0)
    clamp: require (n >= 0 and n <= 10)
```

The listing is stored with the cached pass, so a cached file still shows it. `fpr build`
and `fpr run` are unchanged (their compile output is not shown); `FPR_PRECOND_NOTES=1 fpr
compile` still prints every obligation.

## Tests

- `tests/Preconditions.hs`, extended: fixed-width guards, wrapping and refusal; `require`
  proved, checked, refused, shadowed and as a fact; aliases as contracts and conjoined;
  and the refusals (width literal range, `len` beside a width, alias placements, a
  top-level `require`).
- `tests/conformance/`: `precond-fixed-width`, `precond-require`, `precond-refined-alias`
  (run-time behaviour, blamed checks, exit codes) and `precond-require-refuted`.

Results in a clean worktree: all 51 unit-test suites pass; the push-tier Sol checks run
38 with no unexpected outcome (`trust:std/toml.fpr` stays a known failure), and the
compile budget is within margin (hello +0.8%). The +22.5% seen while recording the
previous change came from uncommitted work in the main checkout, not from main.

## Not done here

- Rule 3 of v1 semantics §7 (Builtin and bounded units refuse an unproved precondition):
  "bounded unit" still has no syntax.
- Refined aliases in result positions would need the function body to prove the
  predicate; refused for now. Aliases take no type parameters.
- `fpr build` does not list checks.
- `len` on a `Vector`, facts on record fields, and `strlen` measures remain as in the
  previous record.
