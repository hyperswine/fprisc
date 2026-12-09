# `Record` replaces `Shape` (9 December 2026)

Kind: decision and delivery record. It amends decision 1 of the
[declaration formers page](2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md)
and the [`Shape`/`Refine` S2 delivery](2026-12-09-SHAPE-REFINE-S2.md): the
former keeps its meaning and changes its word.

## What changed

| Declaration | Now | Refused |
|---|---|---|
| Record | `Point = Record { x : Int, y : Int }.` | `Point = Shape { x : Int, y : Int }.` and the bare `Point = { x : Int, y : Int }.` |

**Decided 9 December (owner):** the former is `Record`.

- **Why.** `Shape` is a common name for a user type (the conformance suite
  itself declared `Shape = Type (Square Int | Circle Int).`), and the pages
  and error messages already say "record value", "record update" and "record
  field". `Struct` is taken by `Sig` implementations.
- **Both old spellings are parse errors that print the rewrite:**
  ``a record is declared with Record: write `Point = Record { ... }.` ``,
  followed by which form was removed.
- **The parsed node is the same** (`TShape`), so nothing after the parser
  changed and no module hash moves. Store blobs and pins keep working.
- **`R = Record.` still names a user type called `Record`,** and a
  constructor may be called `Record`: the former needs `Name = Record {`.
  Likewise `S = Shape.` and a user type `Shape` are ordinary names again.
- **Inline `Record { … }` is not a type.** A bare `{ f : T }` stays the inline
  record type.
- **Sol uses the same parser,** so scripts take the same form and refusals.

## The conversion

`^(\s*[A-Z][A-Za-z0-9_']*\s*=\s*)Shape(\s*\{)` to `\1Record\2` over every
tracked file outside `docs/`: 204 declarations in 91 files (`.fpr` and
`.sol`). Inline test sources were converted by hand (`tests/Preconditions.hs`,
`tests/TypedProgram.hs`, `tests/sol-checks/sol-surface.sol`,
`lsp/test/current-api.js`). The LSP outline, scopes, keywords and both
TextMate grammars know `Record` in place of `Shape`. Earlier pages under
`docs/` keep the spelling of their day.

The message for a refined record field now says "of the record NAME" where it
said "of the record shape NAME".

## Not in this change

- **QOS** converts its own record declarations when it next bumps its fprisc
  pin (the S2 page counted 10 in 8 files, then in the bare spelling).
- **Packages in the registry** (`hdl` and others) that declare records need
  the same one-line rewrite before they build with this compiler.

## Tests

- `tests/conformance/decl-record-refine.fpr` (the former, and `S = Record.`
  naming a user type), `decl-old-record` (bare braces refused),
  `decl-old-shape-former` (`Shape {` refused), `precond-refined-record-field`.
- On macOS ARM64: 62 Haskell unit suites pass; Sol checks 55 run, 54 as
  expected (conformance 48 cases, std golden 65), the one red being
  `compile-budget`, red before this change too; the LSP `current-api` and
  `scopes` tests pass.
