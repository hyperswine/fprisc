# The linearity mark follows `Type` (25 December 2026)

Kind: delivery record for decision 4 of the
[declaration formers page](2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md),
the last of that page's three syntax moves. The other two are in the
[`Shape` and `Refine` delivery](2026-12-09-SHAPE-REFINE-S2.md).

## What changed

| Declaration | Now | Refused |
|---|---|---|
| Linear type | `Handle = Type 1 Int.` | `Handle 1 = Type Int.` |
| With parameters | `Vector a = Type 1 Int.` | `Vector 1 a = Type Int.` |
| With constructors | `Slot a = Type 1 (Empty \| Full a).` | `Slot 1 a = Type (Empty \| Full a).` |

The left of `=` is now a name and its parameters in every declaration, and
the right begins with a former.

- **Straight to S2,** as `Record` and `Refine` went: there is no window in
  which both spellings work, and no warning. The parser has no way to warn
  (§7 of the page), and a warning stage would have needed one built for this
  form alone. The old spelling is a parse error that prints the rewrite, with
  the parameters in their order:
  ``a linear type is marked after Type: write `Vector a = Type 1 ...` (the `Vector 1 a = Type ...` form was removed before 1.0)``
  If a window is wanted after all, it is one arm of the parser
  (`oldLinearDecl` in
  [compiler/Frontend/Parser.hs](../compiler/Frontend/Parser.hs)).
- **Linear is the only multiplicity.** A number other than 1 is refused in
  either place with `the only multiplicity is 1 (linear)`. Until this change
  `T 2 = Type (T Int).` was accepted and meant an ordinary type, which is the
  defect §5 of the page asked to close.
- **A linear `CoType` is still refused,** whichever place the mark stands in.
- **The parsed declaration is the same,** so nothing after the parser changed
  and no module hash depends on the spelling. One module, committed in the old
  spelling by the compiler before this change and in the new spelling by this
  one, has the same version both times
  (`m.v1.0#b3:aa8731a86fda014a6134269017a9ad92`). Pins and stored modules
  keep working.
- **Sol uses the same parser,** so scripts take the same form and the same
  refusals.

## What did not change

- **`T 1` where a type is used.** `f : Map 1 k v -> Int.` still names the
  linear form of `Map`. That is a type, not a declaration, and it was decided
  later (8 December, use-site linearity).
- **The alias of a linear form.** `Map 1 = MapLin.` in `std/map.fpr` and
  `Vector 1 = VectorLin.` in the prelude keep their spelling. They have no
  former for a mark to follow, and what they name is the type `Map 1` as it is
  written where it is used. Whether this form should change too is an open
  point for the owner.

## The conversion

The page's expression, run over every source file outside the dated pages of
`docs/`: 115 declarations in 82 files (`std` 13, `core` 4, Sol's prelude 11,
`sol/lib` 2, examples 3, tests 76, and the living documents). Dated pages keep
the old spelling, as the page says.

The editor knows the new place: the outline still says "(linear)", and both
grammars colour the `1` after `Type` as the linearity mark.

## Other repositories

Each is pinned to its compiler, so nothing breaks until it moves its pin. The
same expression converts them:

```
^([A-Z]\w*) 1((?: [a-z]\w*)*) = Type   →  $1$2 = Type 1
```

| Repository | Declarations | Files |
|---|---|---|
| QOS | 12 | 9 (`programs/mods/` 6, `std/` 3, `sdk/qos/handle.fpr`) |
| Printer dashboard | 6 | 2 |
| qrepo | 2 | 1 |

## Tests

- `tests/conformance/decl-linear-mark` (the three shapes of the new form),
  `decl-linear-mark-twice` (the mark still makes the type linear),
  `decl-old-linear` and `decl-old-linear-params` (refused, with the rewrite),
  `decl-linear-multiplicity` and `decl-old-linear-multiplicity` (a number
  other than 1). Each runs natively and in Sol.
- [tests/LinearForms.hs](../tests/LinearForms.hs) holds the parser: both
  places, the parameters in the rewrite, 0 and 2, `CoType`, and the alias.
- The whole suite runs on the converted tree.
