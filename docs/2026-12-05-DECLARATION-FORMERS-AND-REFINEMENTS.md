# Declaration formers: `Shape`, `Refine`, linearity after `Type`, and what a refinement is

Kind: **proposed amendment**. Written 5 December 2026. The decisions in §1 were
taken by the owner the same day. Nothing here changes code. Read against fprisc
`main` at `2d842ae8`.

**Status (8 December 2026):** the [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
§§1.3, 1.9 keeps §1 (including S2 before the 1.0-rel freeze) and §11.1
(refined results and Shape fields, A10.4) as **1.0 must-land**. Generated
`Pos.check` / `Pos.must` (§11.2) and later Refine growth (§11.3–11.5) are
**1.x**.

*Status (9 Dec 2026):* `Shape` and `Refine` are at S2, straight from nothing
(the §13.4 pace): the old spellings are refused with the rewrite printed and
the tree is converted ([S2 delivery](2026-12-09-SHAPE-REFINE-S2.md)). The
linearity move (§1.4, §5) was done on 25 December, also straight to S2
([delivery](2026-12-25-LINEAR-MARK-AFTER-TYPE.md)).
Refined results (A5, [refined results](2026-12-09-REFINED-RESULTS.md)) and refined constructor fields (A4, [refined fields](2026-12-09-REFINED-FIELDS.md)) are built. Record (`Shape`) fields are refused in 1.0, pointing to a constructor field (decided 9 Dec).
The former `Shape` is renamed `Record` (decided 9 Dec, [Record former](2026-12-09-RECORD-FORMER.md)): read `Record` for `Shape` below.

It continues the [effect and coeffect declaration syntax](2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
amendment: a named thing is declared as `Name = Former …`, and `:` is reserved
for signatures. A survey of the grammar (`compiler/Frontend/Parser.hs`,
`Lexer.hs`, `Syntax.hs`, the language docs and every `.fpr` / `.sol` file in the
tree) found three declaration forms that still break that rule, and one
that breaks it on purpose. §2–§7 settle the syntax. §8–§10 answer a second
question: whether a refinement could be written `MyInt = (i : Int) where i > 0`,
and how it should be checked. §11 is the growth plan for `Refine`, approved
later the same day: it grows, instead of adding a separate `where` mechanism.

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
6. **`Refine` grows; there is no separate `where` form.** Planned work is §11:
   results and Shape fields, generated `Pos.check` / `Pos.must`, then length
   and cross-field predicates; later, type arguments and Refine of Refine.
7. **`Shape` is a declaration former only** (option 1 of the old §13.5).
   Named shapes are the documented base for a cross-field refinement
   (`Bounds = Shape { lo : Int, hi : Int }.` then
   `Range = Refine (r : Bounds | r.lo <= r.hi).`). Bare `{ f : T, … }` stays
   the inline record type. Inline `Shape { … }` is not accepted in type
   position (§11.3, §13.5).

§8–§10 (how a refinement is checked, and the `|` spelling) are a
recommendation. §11 is decided in outline, not built. Remaining open points
are in §13.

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
two do not change. `Shape` is not written in type position (§1.7).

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
- **`tyApp` is unchanged**, except for a refusal: `Shape { … }` in type
  position is a parse error that points at a named `Shape` declaration
  (§1.7). `Shape` as a type name stays legal (`tests/eq.fpr:14`). Do not
  add a production that reads `Shape { … }` as a record type.
- **Nothing is gated.** These are core forms, not an opt-in feature like
  `effects`. They do not touch the profile line.

Cost: three small productions, one lifted helper and the warning channel.
Tests: the old and new forms parse to equal `STop` lists (as group 45 of
`tests/EffectsCheck.hs` does for effects), the `1` in either position, the
refusals (both positions, multiplicity 2), and that `Shape { … }` in type
position is refused.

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
| `Ratio = Type (n : Int \| n >= 0 and n <= 100)`, then `pct 150` | refused at compile time |

The last two probes that insert a check are gaps in the prover, not in the
design (§9.3).

**Resource clauses are a separate system.** `work f <= …` and `alloc f <= …` are
checked against derived cost; `size f <= len xs` is an assumption that callers
substitute (`Parser.hs:1171-1176`), and the resource path no longer trusts an
unproved one (`docs/2026-11-05-VERIFIED-RESULT-SIZES.md`). They are `|` clauses
on signatures, not types, and this page does not merge them with refinements
(§9.4).

**No visibility.** The grammar has no `private` or export form
(`Parser.hs:910-928` lists every top-level production). A user program can call
a std helper that is not meant to be public: `L.lengthGo (1 :: Nil) 0`, with
`lengthGo` defined at `std/list.fpr:76`, checks and runs (exit value 1 on the
built compiler). So a nominal wrapper `Pos = Type (Pos Int)` cannot be a
validated type: anyone can write `Pos (-3)`. Whatever checks construction has
to be built into the declaration itself.

## 9. How a refinement should be checked (recommendation)

Question: could a type-level guard work like `MyInt = (i : Int) where i > 0`;
perhaps through smart constructors and dynamic guards, or by integrating with
the static checks that exist. Three models, against what §8 found.

### 9.1 The options

| | (a) Purely static | (b) Smart constructor, erased inside | (c) Hybrid |
|---|---|---|---|
| Idea | a refined value must be proved at every use; no run-time check exists | the only way to make a `Pos` is `Pos.check : Int -> Option Pos` (and a trapping `must`); inside, the type is trusted | a refinement is a named predicate; membership is settled at each boundary as *proved*, *refused*, or *one listed run-time check*; erased to the base type inside |
| Needs | a solver strong enough for arbitrary verification conditions | a hidden constructor (the language has no visibility, §8), `Option Pos` (refused today as a type argument) | what exists (§8) plus results and fields (decided, A10.4) |
| Input from outside (a parsed number, a config, a message) | cannot be typed unless the program branches in a shape the prover reads | typed through `check` | typed through a boundary: guard, `require`, or the listed check |
| A prover gap (`sum2`, a string literal, §8) | becomes a compile error | irrelevant: nothing is proved | one listed check; answers never change |
| Facts the prover already has (guards, offsets, `require`) | used | **unused**: every use needs `check` and an `Option` | used |
| Cost to existing code | refuses programs that compile today (`unknown k = double k`) | every `Pos` parameter call site changes | none: the parameter behaviour is the one already built |

**(a)** is the Liquid Haskell route. fprisc has no SMT solver and no reference
to one in `compiler/` or the cabal file; its prover is a fixed fragment on
purpose (§8). Adding an SMT dependency runs against the self-contained
toolchain direction (the 0.12.0 compiler had loaded two libraries by absolute
Homebrew path, `docs/2026-11-01-SELF-CONTAINED-TOOLCHAIN.md`). A stronger
fragment can be built inside the compiler, but a purely static rule would still
reject every program that takes a value from outside, and it would turn
today's accepted parameter calls into errors. **Rejected as the model.** The
static part is what we already have, and §9.3 lists cheap ways to grow it.

**(b)** is the right *explicit* tool and the wrong *model*. It throws away the
guards, offsets and `require` facts that already discharge most calls (`if x >
0 then double x else 0` is proved today, with no `Option` in sight). It needs a
hidden constructor the language cannot express, unless the declaration itself
builds the type. A hand-written version already shows the cost: a
`mkPos : Int -> Option Int` followed by `double p` is checked again (§8,
probe), because an `Option Int` carries no fact.

**(c)** is what `Int` amendment A10.4 decided on 2 December (results and
fields checked "with the usual three outcomes: proved, refused, or one blamed
run-time check") and what parameters already do. **Recommended.** It contains
(b): every (b) conversion is a (c) boundary written out, so no model choice
prevents explicit code.

### 9.2 What (c) means concretely

1. **A refinement is a transparent, named predicate** over a base type:
   `Name = Refine (v : Base | p).` It erases to `Base`. A `Pos` is usable as an
   `Int` everywhere, as now. The reverse direction, `Int` to `Pos`, is a
   *boundary*.
2. **Boundaries** are: a parameter (built), a result (A5: checked where the
   function returns, blamed on the function, a fact at every call site), and a
   record or constructor field (A4: checked where the value is built, a fact
   where it is read). Same three outcomes as a call. Not built: A11 puts
   results, then fields, after F2.
3. **Proved is free; decidably false is refused; the rest is one listed
   check.** The unproved case is a run-time check in Base and above, and a
   compile error in Builtin and bounded units (v1.0 semantics §7 rules 3
   and 4; rule 3 is not implemented). "Never silent" is met by listing,
   not by refusing: `fpr check` already prints each inserted check
   (`unknown -> double (n > 0)`, §8). Implicit insertion stays the default in
   Base because parameters already work that way and refusing would break
   programs that compile.
4. **Explicit conversions are ordinary code.** A function whose declared
   result is the refinement is a trapping smart constructor; a result with a
   refined field is a fallible one; `require` is the placeable check:

   ```
   Pos = Refine (n : Int | n > 0).

   # trapping: the check is the function's return, blamed on mustPos
   mustPos : Int -> Pos.
   mustPos n = n.

   # fallible: a refined field is legal (A10.4); the guard proves it, so no check
   MaybePos = Type (IsPos Pos | NotPos).
   checkPos : Int -> MaybePos.
   checkPos n = if n > 0 then IsPos n else NotPos.

   run n = case checkPos n of IsPos p -> double p | NotPos -> 0.   # p carries the fact
   ```

   This is a sketch of intended behaviour, not something the compiler does
   today.
5. **Generated helpers come after results and fields**, not in the first
   slice of `Refine`. §11.2 adds `Pos.check` and `Pos.must` as sugar for the
   two functions above (the fallible one as `Int -> Option Pos`, once that
   result is legal). They add no new outcomes. The repo already uses `must`
   for "unwrap or trap" (`tests/base/admission.fpr:8-9`).
6. **A two-sided bound is also a representation.** `Ratio = Refine (n : Int |
   n >= 0 and n <= 100).` is a bound the compiler may keep raw, and a field of
   that type is stored raw (`Int` amendment A1, A4, A10.3). A one-sided
   refinement such as `Pos` gives facts but no raw form (A1: "one bound is not
   enough").
7. **Identity.** The parser produces the same `TRefine`; no module hash moves.

How the checks would be built, for whoever implements A5 and A4 (a sketch, not
checked against the code): `applyPreconds` already runs over the whole
`[STop]` and keeps a signature table. A refined result becomes a pseudo-call at
the function's return, reusing `goSpine`'s three outcomes
(`Precond.hs:1203`) and `buildChecked`'s bind-once rule (`Precond.hs:1257`). At
a call site the callee's result is bound to a fresh name with its predicate as
a fact, which is how a literal bind records `k == 3` today. A constructor is
treated as a function whose parameters carry its refined fields' predicates; a
pattern that binds the field gets the fact. The pass is syntactic and has no
types, so the predicate reaches an expression only through a bound name.

### 9.3 Prover gaps the probes found

These give a listed check, never a wrong answer, and are independent of the
model:

- **The length of a string literal is not a fact.** `first : NonEmpty -> Int`
  called as `first "hi"` inserts a check, and `first ""` is only a check, not
  refused as decidably false.
- **Two positive terms.** From `a > 0` and `b > 0` the prover cannot show
  `a + b > 0` (`sum2`, §8): it is not a difference constraint
  (`Precond.hs:681`).

### 9.4 Not merged with resource clauses

`work`, `alloc`, `live` and `size` bounds are `|` clauses on signatures
(`Parser.hs:1171-1176`). A refined result could one day state `len result <=
len xs`, but the predicate fragment cannot name a result (§8), and the
resource path distrusts an unproved size annotation
(`docs/2026-11-05-VERIFIED-RESULT-SIZES.md`). Keep the two systems separate.

### 9.5 What this does not give

Refined type arguments (`Option Pos`, `List Pos`, closure captures, uniform
slots) stay refused today: nothing could check them at the construction of a
polymorphic container, and `Int` amendment A2 item 4 keeps uniform slots tagged.
They are later work (§11.4). Predicates outside the fragment (`isEmail s`,
anything calling a function) remain a compile error on the declaration.
Cross-field predicates are planned as §11.3; the form `(v : T | p)` can
already name a whole record, but the prover cannot read field projections yet.

## 10. The spelling of the predicate: `|`, not `where`

Candidates for `MyInt = (i : Int) where i > 0`:

| Form | |
|---|---|
| `Pos = Refine (n : Int \| n > 0).` | **recommended** |
| `Pos = Refine (n : Int) where n > 0.` | a former with `where` |
| `Pos = (n : Int) where n > 0.` | as first written: no former |
| `Pos = Type (n : Int \| n > 0).` | today |

Reasons for the first:

- **One predicate syntax.** `(v : T | p)` is already how a signature
  constrains a parameter (`Parser.hs:1289-1295`: `mp <- optional (pipeSep *>
  expr)`) and how `refinedDecl` reads the alias (`Parser.hs:1356-1362`). The
  two meet in `(n : Pos | n < 100)`, where the alias's predicate and the
  parameter's are conjoined (`Precond.hs:280`). They should read the same.
- **The `|` overload is visual, not grammatical.** `|` already separates ADT
  constructors, case arms, or-patterns, clause guards (`f x | g = …`),
  signature clauses (`| pure`), open-row tails (`{f : T | r}`) and mutation
  classes (`| txn`). Inside a `Refine (…)` it follows a `name : Type` binder,
  and the former word already tells the parser it is not an ADT; the same
  construction parses today. `pipeSep` already excludes `|>` and `|?`
  (`Lexer.hs:148`). `when` was introduced for case-arm guards precisely
  because `|` was taken there (`Parser.hs:632-633`,
  `docs/2026-12-02-PATTERNS-AND-ENUMS-DESIGN.md`); here it is not.
- **`where` costs a word.** It is an identifier in the tree at 19 lines in 4
  files (`tools/fprmeta/fprmeta.fpr` 13, `tests/builtin_export.fpr` 2,
  `tests/sol-checks/std-golden.sol` 2, `examples/inventory.fpr` 2), so it would
  have to be contextual, and it would be a second spelling of the same
  predicate. It also reads as a local-definitions clause to anyone who knows
  Haskell, where this language writes guards with `|`.
- **No former breaks the rule.** `Pos = (n : Int) where n > 0.` has no former
  word, so it is the `Name = {…}` irregularity again (§3): nothing after `=`
  says what is being declared.

## 11. Expanding `Refine`

Decided in outline by the owner, 5 December 2026, after the recommendation in
§8–§10: there is no separate `where` mechanism. `Refine` itself grows, under
the hybrid rule (proved is free, decidably false is refused, otherwise one
listed run-time check). Nothing here is built. The steps are in order; later
work is after 0.19.

### 11.1 Results and Shape fields (A10.4)

The [`Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md) A10.4
already decided this, on 2 December: "Refined types are allowed in results and
in fields (A4, A5), checked at return and at construction with the usual three
outcomes: proved, refused, or one blamed run-time check." A11 puts results,
then fields, after F2. Today both are refused
(`refinedErrors`, `Precond.hs:283-311`, and the probes in §8).

A result is a postcondition (A5): checked where the function returns, blamed
on the function, and a fact at every call site. So `double : Pos -> Pos` with
`double n = n * 2` has to prove or check `n * 2 > 0` at the return, and a
caller may treat the result as a `Pos` without re-proving it.

A field is a boundary at construction and at update:

```
NonNeg  = Refine (n : Int | n >= 0).
Account = Shape { balance : NonNeg }.

opened  : Account.
opened  = { balance = 0 }.          # literal 0 proves n >= 0: no check

credit  : Account -> Int -> Account.
credit a n = { a | balance = a.balance + n }.
```

The literal `{ balance = 0 }` is a record construction (`SRec`,
`Parser.hs:487-488`). `{ a | balance = a.balance + n }` is a record update
(`SUpd`, `Parser.hs:489-497`, including a nested path
`{acc | account.balance = n}`). Infer already types the updated field
(`Infer.hs:451-466`). The precondition pass already walks both forms
(`Precond.hs:1088-1089`) but attaches no field predicate, because a refined
field is refused (`Precond.hs:299`: "in a field of " the shape). Under the
hybrid rule, each field whose type is a refinement is a boundary: the assigned
expression is proved, refused, or given one listed check, and after a
successful construction or update the field is a fact where it is read.

The same check applies to a constructor field (`Type (Ok NonNeg | Err)`),
which A10.4 also covers; the `Account` shape is the representative case.
A field whose type is a *two-sided* refinement is stored raw (A10.3, A4).

This step is the prerequisite of §11.2: `Pos.must` is a function whose result
is a refinement.

### 11.2 Generated helpers `Pos.check` and `Pos.must`

Once results (and, for a fact-preserving `check`, a `Pos` payload) exist,
`Refine` generates two members, with no new outcomes:

```
Pos.check : Int -> Option Pos.
Pos.must  : Int -> Pos.
```

`must` is the trapping constructor of §9.2 item 4 (`mustPos n = n`): the
return is the boundary, blamed on `Pos.must`. `check` is the fallible one:
`None` when the predicate fails, `Some p` when it holds, and `p` carries the
fact. The prover still discharges at a call where it can: `Pos.must 5` and
`Pos.check 5` are proved (the literal is a fact, as `double 5` is today, §8);
`Pos.must 0` is refused; `Pos.must k` is one listed check. This answers §13.1.

The names follow the struct expansion already in the compiler:
`expandStructs` turns `Int = Struct { min = … }` into a global `Int.min` and
a record (`Struct.hs:83-107`, `qual n f = n ++ "." ++ f`). `Pos.check` and
`Pos.must` are the same kind of qualified global, generated from the `TRefine`
rather than from a `TStruct`. A user definition of the same name is a
duplicate and is refused.

**No-visibility does not make these a confidentiality boundary.** The grammar
has no `private` or export form (§8). Once results are legal, anyone can still
write `f : Int -> Pos; f n = n`, and the hybrid check at `f`'s return is what
stops a bad value: `f 0` is refused, `f k` is one listed check, just as
`Pos.must` is. Raw values therefore flow *in* only through a boundary, whether
the function is generated or written by hand. The helpers are sugar, not a
hidden constructor. Values also flow *out* freely: a `Pos` erases to `Int`
(§9.2 item 1).

**`Option Pos` and this step.** `Pos.check : Int -> Option Pos` puts `Pos` in
a type argument of `Option` (a Core builtin, `std/option.fpr:10-12`), which
`refinedErrors` refuses today and which §11.4 leaves until after typed
binders. `Pos.must : Int -> Pos` needs only §11.1. For `check` to ship in
this step rather than wait for §11.4, either:

- allow `Option R`, when `R` is a refinement, as a first slice of §11.4, used
  as a result (narrower than `List Pos` in a container), or
- generate a dedicated sum `Pos.Checked = Type (Some Pos | None)`, whose
  payload is a constructor field, already legal under A10.4 / §11.1.

The first matches the signature above; the second needs no type-argument
rule. Which one is an open point (§13.1).

### 11.3 Beyond `Int`: lengths, and cross-field predicates

Two extensions share a prerequisite: growing the decidable fragment
(`validatePre` / `okA`, `Precond.hs:366, 414-424`). They do not change the
hybrid rule.

**Length refinements.** The form already exists and already works as a
parameter contract. Run on the built compiler:

```
NonEmpty = Type (s : String | len s > 0).
first : NonEmpty -> Int.
first s = charAt s 0.
```

`len` on a `String` or `List` is in the fragment (`okA` accepts
`len` / `listLen` / `strlen`, `Precond.hs:419-420`; `Vector` is not, because
it is linear, `Precond.hs:232-246` and `validatePre`'s message at `:389-395`).
`if strlen t > 0 then first t else 0` is proved. The gap is that **the length
of a string literal is not a fact** (§8, §9.3): `first "hi"` inserts a check,
and `first ""` is only a check, not refused as decidably false. Closing that
gap is a prerequisite of this step: without it, `NonEmpty` is much less useful
at literal call sites, which is where a length refinement should be free or a
compile error. After the former change the declaration is
`NonEmpty = Refine (s : String | len s > 0).`; the meaning does not change.
A `List` analogue is the same atom (`len xs > 0`).

**Cross-field predicates.** A refinement of a whole named shape, for example:

```
Bounds = Shape { lo : Int, hi : Int }.
Range  = Refine (r : Bounds | r.lo <= r.hi).
```

`Shape` is a declaration former only (§1.7): `Refine (r : Shape { lo : Int, hi : Int } | …)`
is not accepted. Bare `{ f : T, … }` stays the inline record type (already
in `tyApp` as `recordTy`, `Parser.hs:1333-1345`). A refinement of one also
already parses, as today's `Type (r : { lo : Int, hi : Int } | r.lo <= r.hi)`,
and remains possible; it is just not the documented form. Run on the built
compiler, both the named-shape base (`Box = { lo : Int, hi : Int }.` then
`Range = Type (r : Box | r.lo <= r.hi).`) and the bare inline record type
are refused by the fragment, not the binder:

```
precondition on span (r): outside the decidable fragment: <pred> <= <pred>
```

`okA` (`Precond.hs:414-424`) and `fragA` (`Precond.hs:1313-1320`) accept
variables, literals, `len`, and `+ - *`. They do not accept a field
projection (`SProj`, `Syntax.hs:34`). `renderP` (`Precond.hs:488-499`)
therefore prints the projection as `<pred>`. The blocker is the fragment,
not the binder form `(v : T | p)`, which already names the whole record as
`v`.

For the fragment to decide `r.lo <= r.hi` it needs: `r.f` as an atom when
`r` is a record variable and `f` a field; facts `r.f == e` (or bounds on
`r.f`) from a construction `{ lo = e, hi = e' }` and from an update
`{ r | lo = e }`; and the usual interval and difference reasoning over those
atoms. A path update is the same at the last field. After a value is a
`Range`, `r.lo <= r.hi` is a fact in the body, as a `Pos` parameter is today
(`ownFacts`, `Precond.hs:910`).

### 11.4 Later: refined type arguments

`List Pos` and `Option Pos` stay refused until typed binders exist, after
0.19. A polymorphic container would have to check the predicate at each
`Cons` or `Some`, and `Int` amendment A2 item 4 keeps uniform slots tagged.
This is a type-system change, not a declaration-syntax one. A narrow `Option R`
used only as the result of `R.check` may come earlier, as §11.2; general
`List Pos` does not.

### 11.5 Later: Refine of Refine

```
Port = Refine (p : Pos | p <= 65535).
```

Today this is refused: "the refined type Pos is used as the base of Port"
(`refinedErrors` on `TRefine`, `Precond.hs:300`). `expandRefined` only
rewrites a *parameter* whose type is a refinement, and only looks at a
nullary alias (`TCon a []`, `Precond.hs:274-281`).

The intended meaning is inheritance by conjunction, which is already how a
refined parameter with its own predicate is expanded
(`Precond.hs:280`: `SBin "and" (substV v (SVar u) q) p`). `Port` would erase
to `Int` with `p > 0 and p <= 65535`; a `Port` would be usable as a `Pos`,
and a `Pos` used as a `Port` would be a boundary on the remaining conjunct
`p <= 65535`. Nesting is flattening, not a new kind of type. It waits until
results and fields exist, so a `Port` result is checked against the full
conjunction.

## 12. What does not change

- Expressions, signatures (including the inline record type `{ f : T }`),
  `Sig`, `Struct`, `Layout`, `Effect`, `Coeffect`, `use`, aliases and file
  markers. `Shape` is not added as a type constructor (§1.7).
- The predicate fragment and the prover (§8). Growing them is separate work
  (§9.3).
- Signature clause forms (`name : unsafe T`, `| pure`, …) are a different
  irregularity and are not in this page.

**Stale text in v1.0 semantics (not fixed here).** The draft still says "there
is no unary minus" (§1, lines 69-70) and that `fn` refuses `_` and patterns
(§3, lines 162-163). Main parses a prefix `-` (`Parser.hs:217-221`) and `fn`
parameters that are `_` or patterns (`Parser.hs:130-152`); both are covered by
`tests/SurfaceErgonomics.hs`.

When S0 is built, update v1.0 semantics §1 (the formers list and the `use`
exception) and the §2 rows for Type, Record shape and refined aliases.

Order of work: (1) S0 for the three forms with the tree converted and tests, as
one change; (2) the planned steps of §11, in that order, after F2; (3) S1, then
S2 before 1.0-rel. The string-literal length gap is a prerequisite of §11.3
and can land at any time.

## 13. Open points for the owner

1. **Generated members.** Decided (§11.2): `Refine` generates `Pos.check` and
   `Pos.must` once results and fields exist, as `Int.min`-style qualified
   globals (`Struct.hs:83-107`). Remaining: can `Pos.check : Int -> Option Pos`
   ship in that step by allowing `Option R` as a result only (a first slice of
   §11.4), or does it wait, or does it use a dedicated sum
   `Type (Some Pos | None)` under §11.1?
2. **Refined type arguments.** Moved to later work (§11.4): keep `List Pos`
   and general `Option Pos` refused until typed binders exist, after 0.19.
   The only question left is the narrow `Option R` slice in (1).
3. **Default for the unproved case.** Keep the implicit, listed check in Base
   and above (recommended; it is what parameters do today), or add an opt-in
   strict mode that refuses every unproved refinement, through the profile line
   as `effects` did?
4. **Pace.** S1 needs the warning channel in §7. Ship S0 and S1 together and S2
   at 0.19, or go from S0 straight to S2 because the counts are small (205, 9
   and 20 declarations)? The effects amendment asked the same question
   (its §7.3).
5. **Inline `Shape` in a type.** Decided (§1.7, option 1): named shapes only.
   `Shape` is a declaration former; bare `{ f : T, … }` stays the inline type;
   inline `Shape { … }` is not accepted in type position. That avoids two
   spellings of the same type, keeps a structural record type from looking
   nominal, keeps signatures quieter, and needs no extra normalisation for
   module hashes, `--lib` interfaces or the LSP. A refinement of a bare
   inline record type already parses and remains possible; the documented
   form is a named shape (§11.3).
