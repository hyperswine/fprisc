# Declaration formers: `Shape`, `Refine`, linearity after `Type`, and what a refinement is

Kind: **proposed amendment**. Written 5 December 2026. The decisions in §1 were
taken by the owner the same day. Nothing here changes code. Read against fprisc
`main` at `2d842ae8`.

It continues the [effect and coeffect declaration syntax](2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
amendment: a named thing is declared as `Name = Former …`, and `:` is reserved
for signatures. A survey of the grammar (`compiler/Frontend/Parser.hs`,
`Lexer.hs`, `Syntax.hs`, the language docs and every `.fpr` / `.sol` file in the
tree) found three declaration forms that still break that rule, and one
that breaks it on purpose. §2–§7 settle the syntax. §8–§11 answer a second
question: whether a refinement could be written `MyInt = (i : Int) where i > 0`,
and how it should be checked.

Two clauses in this page repeat and extend decisions that already exist:
[`Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md) A10.4 (refined
types are legal in results and fields) and the precondition layers of
[v1.0 semantics](2026-11-26-V1-SEMANTICS.md) §7. Where this page and those
differ, they win.

## 1. Decisions

Taken by the owner, 5 December 2026:

1. **Record shapes get a `Shape` former.**
   `Point = Shape { x : Int, y : Int }.` replaces `Point = { x : Int, y : Int }.`
2. **`use` stays lowercase**, as a documented exception to the `Name = Former`
   rule. There is no `Use` migration (§2.1).
3. **Refinements get a `Refine` former**, so `Type` always means "a type with
   constructors": `Pos = Refine (n : Int | n > 0).` replaces
   `Pos = Type (n : Int | n > 0).`
4. **The linearity `1` moves after the former. Type parameters stay before
   `=`.** `Handle 1 = Type Int.` becomes `Handle = Type 1 Int.`, and
   `Vector 1 a = Type Int.` becomes `Vector a = Type 1 Int.`
5. **Migration is the same as for effect declarations:** S0 accepts both
   forms, S1 accepts the old form with a warning, S2 refuses it, and S2 lands
   before the 1.0-rel freeze (§6).

§8–§11 (refinements) are a recommendation, not a decision. Their open points
are in §12.

## 2. The rule, and where it stands after this change

| Declaration | Form | After this page |
|---|---|---|
| Type with constructors | `Card = Type (Card Int String Int).` | same; linearity moves (§5) |
| Refinement | `Pos = Type (n : Int \| n > 0).` | `Pos = Refine (n : Int \| n > 0).` |
| Record shape | `Point = { x : Int, y : Int }.` | `Point = Shape { x : Int, y : Int }.` |
| Interface | `Arith = Sig { add : t -> t -> t }.` | same |
| Implementation | `IntNum = Struct Arith { … }.` | same |
| Memory layout | `Regs = Layout { ctrl : U32 }.` | same |
| Effect, coeffect | `Process = Effect { … }.`, `C = Coeffect T.` | same |
| Import | `A = use "path".` | same: documented exception (§2.1) |
| Name alias | `T = M.T.` | same: not a former, it points at an existing name |
| File markers | `profile base.`, `unsafe base.`, `deprecated "path".` | same: they name no entity |

`Shape` and `Refine` follow the convention the effects amendment set: a
former is contextual, meaningful only right after `Name =` (as `Layout`,
`Effect` and `Coeffect` already are, `Parser.hs:1044-1056`, `1102`).
They are **not** added to `reserved` (`Lexer.hs:61`: `fn case of if then else
Type Sig Struct use`). `Shape` is a type name in the tree today
(`tests/eq.fpr:14`: `Shape = Type (Nought | One a | Two a b).`), which stays
legal.

### 2.1 Why `use` stays lowercase

`use` is the only lowercase former and one of the ten reserved words
(`Lexer.hs:61`). Capitalising it would touch 2,058 import lines (tests 823,
examples 396, std 347, tools 195, machine 140, sol 97, other 60) for the one
rule it would regularise, and Sol scripts write lowercase aliases
(`sol/lib/auth.sol:8`: `base = use "base".`). The owner kept it. The rule in
the language reference becomes: *declarations are `Name = Former …`; the
formers are `Type`, `Refine`, `Shape`, `Sig`, `Struct`, `Layout`, `Effect`,
`Coeffect`; `use` is the one lowercase exception.*

## 3. `Shape`

Today, `std/geom.fpr:13-15` and `std/supervisor.fpr:31`:

```
Point = { x : Int, y : Int }.
Vec2  = { x : F64, y : F64 }.
Child = { name : String, run : Int -> Unit, cap : A.Cap }.
```

Proposed:

```
Point = Shape { x : Int, y : Int }.
Vec2  = Shape { x : F64, y : F64 }.
Child = Shape { name : String, run : Int -> Unit, cap : A.Cap }.
```

This is the only common named declaration that uses `Name =` with no former
at all (`shapeAlias`, `Parser.hs:1387-1399`). With a former the parser can
commit once `Name = Shape` is read, as `layoutDecl` does after `Name = Layout`,
so an error inside the braces says what was expected. It also separates three
things that share braces today: a shape declaration, a record value
`{x = 1}`, and an inline record type in a signature `{x : Int}`. Those last
two do not change.

Shapes take no parameters and no `Sig`-style untyped fields. Every field has a
type, as now. The parser produces the same `TShape`, so no hash moves.

## 4. `Refine`

Today, `std/math.fpr:44` and `std/program.fpr:28`:

```
NonZero  = Type (b : Int | b != 0).
ExitCode = Type (code : Int | code >= 0 and code <= 255).
```

Proposed:

```
NonZero  = Refine (b : Int | b != 0).
ExitCode = Refine (code : Int | code >= 0 and code <= 255).
```

`Type (n : Int | …)` is a refinement only because the parenthesis starts
with a lowercase binder and a colon, where a constructor starts with an
uppercase name (`refinedDecl` is tried before `typeDecl`, `Parser.hs:1351-1377`
and `topDecl` at `910-928`). So `Type` today means an ADT, a newtype, or a
refinement depending on what follows. After this change it means only the
first two. The parser produces the same `TRefine`, so no hash moves.
The spelling of the predicate (`(v : T | p)`) is unchanged and is discussed
in §10.

## 5. The linearity `1` after the former

Today, `core/prelude.fpr:16,22` and `std/ownedtransport.fpr:7-8`:

```
Handle 1 = Type Int.
Vector 1 a = Type Int.
Connection 1 s = Type (Connection (T.Connection s)).
Opened 1 s = Type (Opened (Connection s) | OpenFailed T.Failure).
```

Proposed (type parameters stay before `=`, the `1` follows `Type`):

```
Handle = Type 1 Int.
Vector a = Type 1 Int.
Connection s = Type 1 (Connection (T.Connection s)).
Opened s = Type 1 (Opened (Connection s) | OpenFailed T.Failure).
```

The `1` is the oddity: every other thing between a name and `=` is a lowercase
type parameter, and this one is an integer. After the move, the left of `=`
is `Name params` for every declaration and the right is `Former …`.
The shape of the right side after `Type` is unambiguous: an integer is not a
type atom, so `Type 1 Int` and `Type 1 (A | B)` read as "linear, then the
newtype or the constructors". With params and linearity together,
`Matrix 1 a = Type (Mat Int Int (Vector a)).` (`sol/lib/matrix.sol:25`)
becomes `Matrix a = Type 1 (Mat Int Int (Vector a)).`

**An existing defect to close in the same change.** `typeDecl` reads any
integer in the old position and keeps only whether it is 1
(`Parser.hs:1377`: `TType n (mult == Just 1) params cons`). Run on the built
compiler, `T 2 = Type (T Int).` is accepted and means an ordinary,
non-linear type. Nothing in the tree writes a multiplicity other than 1. The
new position accepts only `1`; any other integer, in either position, is a
parse error ("the only multiplicity is 1 (linear)").

## 6. Occurrences and migration

Counted by line-anchored regular expressions over every `.fpr` and `.sol` file
outside `.git` and build directories (1,046 files), at `2d842ae8`:

| Rewrite | Declarations | Where |
|---|---|---|
| `Name = {` → `Name = Shape {` | 205 | std 37, examples 75, tests 51, machine 24, tools 9, sol 9 |
| `Name = Type (v : T \| p)` → `Name = Refine (…)` | 9 | std 4 (`math`, `program`, `pagination` ×2), examples 4, tests 1 |
| `Name 1 params = Type …` → `Name params = Type 1 …` | 20 (9 of them with params) | std 5, core 4, tests 6, examples 3, sol/lib 1, machine 1 |
| `use` | 0 | unchanged (2,058 sites) |

Inline test sources also need the same rewrite by hand or by the same
expressions: about 14 lines in `tests/*.hs` (one shape, six refinements, seven
linear types) and the source string at `tests/sol-checks/sol-preconds.sol:8`.
Old forms in historical `docs/` pages are not rewritten; four pages show
the refinement form.

| Phase | Old form | New form |
|---|---|---|
| S0 | accepted, silently | accepted; the tree is converted in the same change |
| S1 | accepted with a deprecation warning that prints the new spelling | the documented form |
| S2 (before 1.0-rel) | refused, with the rewrite printed | the only form |

The rewrite is mechanical and the tree converts with three expressions, as the
effect declarations did:

```
^([A-Z]\w*\s*=\s*)\{                   →  $1Shape {
^([A-Z]\w*\s*=\s*)Type(\s*\(\s*[a-z])  →  $1Refine$2
^([A-Z]\w*) 1((?: [a-z]\w*)*) = Type   →  $1$2 = Type 1
```

The second expression is safe because a constructor starts with an uppercase
name, so a lowercase first token inside the parenthesis is a binder. The
first applies only at column 0 to an uppercase name: a top-level binding is
always lowercase, so no record value is rewritten.

S2 must land before the 1.0-rel freeze: removing an old form afterwards would
break programs that used it.

## 7. Parser changes

All three forms produce the existing nodes (`TShape`, `TRefine`, `TType`), so
nothing after parsing changes and no module hash depends on which spelling a
file uses. In `compiler/Frontend/Parser.hs`:

- **`shapeFormer`**, beside `shapeAlias`. Lift `shapeAlias`'s local
  `fieldDecl` to a top-level `shapeFields` and reuse it:

  ```haskell
  shapeFormer :: P STop
  shapeFormer = do
    n <- try (upperName <* eqSign <* keyword "Shape" <* lookAhead (symbol "{"))
    fs <- braces (shapeFields `sepBy1` symbol ",")
    dotTerm
    pure (TShape n fs)
  ```

  The `lookAhead` keeps `S = Shape.` an alias to a user type named `Shape`
  (`tests/eq.fpr:14`). It is the one place this differs from
  `effectFormer`, which commits straight after `Name = Effect`
  (`Parser.hs:1046`); no user type is named `Effect`.
  Order in `topDecl`: before `try shapeAlias` and `try otherAlias`.
- **`refinedDecl`** (`Parser.hs:1351`): `keyword "Type"` becomes
  `keyword "Refine"` in S2; in S0 and S1 it is `keyword "Refine" <|> keyword
  "Type"`. After S2, `Pos = Type (n : Int | n > 0).` falls through to
  `typeDecl`, which would report "expected a constructor"; give it a
  dedicated message that prints the `Refine` spelling.
- **`typeDecl`** (`Parser.hs:1366`): read `mult1 <- optional integer` after
  `keyword "Type"` as well as the old `mult0` before the parameters. Both
  present is an error; the result must be `Nothing` or `Just 1`; `mult0` is
  the S0/S1 spelling.
- **A warning channel for S1.** `programWith` returns only
  `Parsec Void String [STop]` (`Parser.hs:886`), so a form cannot warn today.
  The `$deprecated` mechanism the effects amendment mentions is for module
  paths (`compiler/StdDeprecations.hs:1-14`), not for a syntax form. The
  parser state `Gate` (`Lexer.hs:35`) already carries per-file flags out of the
  run; add a list of warnings there and return it from a new entry point beside
  `programWith`. It has two callers
  (`Compiler/Compile/Support.hs:196`, `Frontend/ProjectProfile.hs:99`). The
  warnings must not enter the parsed tops, or the module hash would depend on
  the spelling. This is the one real cost of S1; S0 and S2 need nothing like it.
- **Nothing is gated.** These are core forms, not an opt-in feature like
  `effects`. They do not touch the profile line.

Cost: three small productions, one lifted helper and the warning channel.
Tests: the old and new forms parse to equal `STop` lists (as group 45 of
`tests/EffectsCheck.hs` does for effects), the `1` in either position, and the
refusals (both positions, multiplicity 2).

## 8. What a refinement is today

Everything in this section was read in `compiler/Precond.hs` and `Parser.hs`
and checked by running small programs on the built `fpr 0.18.0-dev`
(built from `d8330587`; `Precond.hs` has no commits since, and the refinement,
type and shape productions in `Parser.hs` are unchanged). Probe sources are not
in the repo; each result quoted below is the compiler's own output.

**A refined alias is a parameter contract, and nothing else.**
`refinedDecl` builds `TRefine n v t p` (`Parser.hs:1351-1364`,
`Syntax.hs:95`). `expandRefined` (`Precond.hs:262-281`) rewrites a signature
so that a parameter whose type is the alias takes the base type and the
alias's predicate, conjoined with the parameter's own
(`Precond.hs:280`: `SBin "and" (substV v (SVar u) q) p`). After that the rest
of the compiler sees an ordinary precondition. So an alias is transparent: a
`Pos` is an `Int` everywhere, and nothing makes a value "be" a `Pos`.

**Anywhere else it is refused.** `refinedErrors` (`Precond.hs:283-311`)
refuses an alias as a result, a record or constructor field, a type argument,
or the base of another alias. Observed:

```
the refined type Pos is used as the result of mk: a refined type can only be a parameter's type (nothing checks it there)
the refined type Pos is used in a field of Box: a refined type can only be a parameter's type (nothing checks it there)
the refined type Pos is used as the base of Pos2: ...
```

The `Int` amendment A4–A5 and decision A10.4 already settled that results and
fields become legal. That is not built (§A11 lists it second, after F2).

**The predicate is a small decidable fragment.** `validatePre`
(`Precond.hs:366-445`) accepts comparisons (`== != < <= > >=`) over `+ - *` of
variables and integer literals, `len` of a `List` or `String`, fixed-width
`trunc` constants, combined with `and` / `or`. Anything else is a compile
error on the declaration, "never a silent fallback" (`Precond.hs:21-27`). A
free name (`n < foo`) is refused: only the binder and the signature's other
named parameters are in scope. `NonEmpty = Type (s : String | len s > 0)`
works as a refinement of `String`.

**What proves it. There is no SMT solver.** `entailsI` (`Precond.hs:632-684`)
proves a goal from facts by (1) constant evaluation, (2) interval and
not-equal bounds on a variable, (3) matching a fact syntactically, and (4)
difference constraints closed by shortest paths (`closure`,
`Precond.hs:797`). Comments at `Precond.hs:671-682` say what is out: "two
same-signed terms or a coefficient other than 1 is not a difference
constraint and contributes nothing". The cabal file has no solver
dependency, and `compiler/` has no reference to one. The line between provable
and run-time checked is deliberately stable (`Precond.hs:21-27`).

**Where facts come from** (`Precond.hs:11-20`, `goE` and `applyPreconds`):
the function's own preconditions (so a `Pos` parameter is a fact in the body),
clause guards, `case` on a comparison or an integer-literal arm, literal
`k = 3;` bindings, the negation of an earlier clause's guard, and `require`.

**The three outcomes** (`PreStatus`, `Precond.hs:456`): *discharged* (free),
*refuted* (decidably false: refused at compile time, as v1.0 semantics §7 rule
2), or one *run-time check* that traps at the call site and names the caller.
Escaping function values go through checked entries, so a callback cannot
discard the contract (`Precond.hs:41-47`, and the probe below). Proved
predicates are also left for the code generator as assumptions
(`docs/2026-12-01-ASSUME-FACTS.md`).

**`require`** (`requireCall`, `settleRequire`, `Precond.hs:1139,1285`) is the
placeable form: a block statement `_ = require (n > 0) "msg";` has the same
three outcomes and makes its condition a fact for the rest of the block. There
is no `insist` or `must` in the language: those names in the tree are local
helpers (`tests/base/admission.fpr:8-9` defines `must (Ok a) = a`,
`must (Err why) = error why`; `tools/build-static-arena.sol:15` defines
`insist`).

**Probes** (`fpr check` lists the inserted checks; `fpr run` shows the trap):

| Program | Result |
|---|---|
| `double : Pos -> Int.` then `double 5` | proved, no check |
| `double 0` | refused: "double requires (n > 0, given 0), which is false here" |
| `if x > 0 then double x else 0`; `f x \| x > 3 = double x.`; `f x \| x >= 0 = double (x + 1).` | all proved |
| `inc : Pos -> Int. inc a = double (a + 1).`; `pass a = double a` | proved from the own precondition |
| `unknown k = double k` | one check: "unknown -> double (n > 0)"; run: "precondition violated: double requires (n > 0), got n=0 (in unknown)" |
| `sum2 : Pos -> Pos -> Int. sum2 a b = double (a + b).` | **one check**, though `a > 0` and `b > 0` imply it: two same-signed terms |
| `dec : Pos -> Int. dec a = double (a - 1).` | one check (correct: `a - 1` may be 0) |
| `map double xs` | one check, blamed "in higher-order call" |
| `mkPos n = if n > 0 then Some n else None`, then `case mkPos n of Some p -> double p` | the call `double p` is checked again: a hand-written smart constructor gives no fact |
| `first : NonEmpty -> Int` called as `first "hi"` | **one check**, though the length of a literal is known; `first ""` is also only a check, not refused |
| `Ratio = Type (n >= 0 and n <= 100)`, `pct 150` | refused at compile time |

The last two probes that insert a check are gaps in the prover, not in the
design (§9.3).

**Resource clauses are a separate system.** `work f <= …` and `alloc f <= …` are
checked against derived cost; `size f <= len xs` is an assumption that callers
substitute (`Parser.hs:1171-1176`), and the resource path no longer trusts an
unproved one (`docs/2026-11-05-VERIFIED-RESULT-SIZES.md`). They are `|` clauses
on signatures, not types, and this page does not merge them with refinements
(§9.4).

**No visibility.** A module cannot hide a constructor: user code can call the
`*Go` helpers of std (`NOTES` item 10 of the 2 December expressiveness review,
probe `p_vis`; the owner's `Int` amendment and the 1.0 std split carry the fix
as additive-to-add, breaking-to-hide). So a nominal wrapper
`Pos = Type (Pos Int)` cannot be a validated type: anyone can write `Pos (-3)`.
Whatever checks construction has to be built into the declaration itself.
