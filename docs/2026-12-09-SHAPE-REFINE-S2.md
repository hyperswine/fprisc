# `Shape` and `Refine` at S2 (9 December 2026)

*Later the same day:* the former `Shape` was renamed `Record`
([Record former](2026-12-09-RECORD-FORMER.md)); `Shape {` is now refused too.

Kind: delivery record for decisions 1, 3 and 5 of the
[declaration formers page](2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md).

## What changed

| Declaration | Now | Refused |
|---|---|---|
| Record shape | `Point = Shape { x : Int, y : Int }.` | `Point = { x : Int, y : Int }.` |
| Refinement | `Pos = Refine (n : Int \| n > 0).` | `Pos = Type (n : Int \| n > 0).` |

- **Straight to S2,** as Jack asked (9 Dec): there is no S0 or S1 window and
  no warning channel. An old spelling is a parse error that prints the
  rewrite:
  - `a record shape is declared with Shape: write `Point = Shape { ... }.``
  - `a refinement is declared with Refine: write `Pos = Refine (...).``
- **The parsed nodes are the same** (`TShape`, `TRefine`), so nothing after
  the parser changed. Module hashes do not depend on the spelling: a module
  committed in the old spelling by the previous compiler and the same module
  in the new spelling by this one both commit as `m.v1.0#a9d00c1a0901d49b`.
  Store blobs and pins keep working.
- **`S = Shape.` still names a user type called `Shape`.** The former needs a
  `{` after it (the page's `lookAhead`). `Refine` is likewise a former only
  before `(`.
- **Inline `Shape { … }` is not a type** (decision 5). A bare `{ f : T }` stays
  the inline record type.
- **Sol uses the same parser,** so scripts take the same forms and refusals.

## The conversion

The page's expressions, run over every tracked `.fpr`, `.sol` and `.in` file
outside `docs/`: 202 shapes and 7 refinements in 94 files. Inline test sources
were converted by hand (`tests/Preconditions.hs`, `tests/TypedProgram.hs`,
`tests/sol-checks/sol-preconds.sol`, `lsp/test/current-api.js`). Historical
pages under `docs/` keep the old spelling, as the page says.

The LSP knows both formers: the outline (`Shape` with its fields, `Refine` as a
type), scopes, semantic keywords and both TextMate grammars.

## Not in this change

- **The linearity move** (decision 4: `Handle 1 = Type Int.` becomes
  `Handle = Type 1 Int.`) is a separate change. It landed on 25 December
  ([delivery](2026-12-25-LINEAR-MARK-AFTER-TYPE.md)).
- **Refine's growth** (§11): results landed separately (#182, A5), and fields,
  `Pos.check`/`Pos.must` and the rest are still to do.
- **QOS** converts its own 10 shape declarations in 8 files when it next bumps
  its fprisc pin. None of its committed store blobs uses an old spelling.

## Tests

- `tests/conformance/decl-shape-refine.fpr` (both formers, and `S = Shape.`
  naming a user type), `decl-old-shape` and `decl-old-refine` (refused,
  with the rewrite).
- The whole suite runs on the converted tree.
