# Refined constructor fields (9 December 2026)

Kind: delivery record for A4 (decided A10.4) of the
[`Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md), constructor half.
Record (`Shape`) fields and raw storage are **not** in this change; see the end.

```
Pos = Refine (n : Int | n > 0).
MaybePos = Type (IsPos Pos | NotPos).

checkPos : Int -> MaybePos.
checkPos n = if n > 0 then IsPos n else NotPos.      # proved: no check

run : Int -> Int.
run n = case checkPos n of IsPos p -> double p | NotPos -> 0.   # p > 0 is a fact
```

## What a refined constructor field does

- **A refined alias is legal as the whole type of a constructor field.** It
  erases to its base type; `List Pos` or `Option Pos` as a field is still
  refused ("in a constructor of T"), as in parameters.
- **Construction is a boundary with the usual three outcomes:** the predicate
  is proved (free), refused when false here (`bad: W requires (n > 0, given 0),
  which is false here`), or one run-time check that blames the construction
  site (`precondition violated: W requires (n > 0), got n=-1 (in mk)`).
- **How it is built:** `Precond.expandRefined` gives each constructor `C` with
  a refined field a generated function `$new:C` (a signature whose parameters
  carry the field predicates, and a body that applies `C`) and rewrites every
  construction of `C` to it. So partial application (`List.map (Item "m" 4)`),
  constructors passed as values, aliases (`W2 = M.W`) and constructors used
  from another module all get the existing checked entries. Patterns keep
  naming `C`. The generated name never shows in messages or `fpr check`.
- **A pattern that binds the field knows the predicate.** In a `case` arm, a
  clause parameter, a `<-` guard and a block pattern bind, `IsPos p` gives
  `p > 0` (and `p` an exact `Int`), so `double p` costs nothing.
- **Module hashes do not move.** Nothing here changes the parsed AST.
- **Sol** shares the pass: `> print (W 0).` is refused before anything runs.

## Tests

- `precond-refined-field` (proved, fact from patterns, partial application,
  a blamed check; exit 1) and `precond-refined-field-refuted` (conformance).
- `tests/Preconditions.hs`: field allowed; `List Pos` field and a `Shape` field
  still refused. `sol-preconds.sol`: refused, checked and proved in Sol.

## Not in this change

- **`Shape` (record) fields.** Still refused ("in a field of R"). A `Shape`
  is a structural alias: `P = Shape { x : Int }` and `Q = Shape { x : Int }`
  are the same type, and a refinement erases to its base, so nothing in the
  type says which records carry the predicate. Checking a record literal would
  need a rule for which literals count, and a read fact `r.x > 0` would be
  unsound for a record built elsewhere. This needs a decision (options in the
  PR description).
- **Raw storage of a field whose type is a two-sided bounded refinement**
  (A10.3). It is a layout change (`fpr_layout_raw_mask`), not a semantic one:
  a `Pct` field is still a tagged `Int` today.
- **`Pos.check` / `Pos.must`** (formers page §11.2).
