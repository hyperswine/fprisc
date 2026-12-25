# Patterns and payload-free enums

Kind: **design**. Written 2 December 2026 against fprisc
main `e2925c9`. It proposes the language work from items 3 and 4 of the
2 December expressiveness review: richer patterns, and a way to stop
encoding enumerations as `Int`. Counts below are grep line counts from
that review (clones of fprisc, terra-ii, newstorygame, qos, printer,
inventory, grapher, dungeon, logbook on 2 December) and are approximate.

**Status (8 December 2026):** Patterns Slice 1 has landed (`46c08cbf`:
or-patterns, contextual `as`-patterns, case `when` guards, irrefutable
`fn` patterns including `_`). The [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
§1.9 makes the **refutable-`let` compile error** a 1.0 must-land (breaking,
not built). Catch-all lint stays a warning through 1.0. Payload-free
`Enum.*` / derived `<` are **1.x** additive.

This page does not decide syntax by itself. A clause becomes a rule when
it is accepted and has a conformance case, as
[V1-SEMANTICS](2026-11-26-V1-SEMANTICS.md) requires.

## What already exists

The shared parser is [compiler/Frontend/Parser.hs](../compiler/Frontend/Parser.hs)
(`pattern'`, `patApp`, `patAtom`, `lamParam`). Patterns today, also listed
in V1-SEMANTICS §6:

- `_`, a variable, a non-negative integer literal, a string literal,
  `Con p*`, `(p, q)`, `[p, q]`, `p :: q`, `{f, g}` (named fields, never
  fails), `(s : SigName)`.
- No negative literal, float, as-pattern, or-pattern, pattern nested
  inside a record, or pattern in a lambda.
- `fn` parameters are lowercase names or `_` (`lamParam`; conformance
  `lambda-wildcard`). The [decide] in V1-SEMANTICS §3 that `fn` refuses
  `_` is stale; it still refuses patterns (`fn (a, b) ->` is a parse
  error, "expecting '_'").
- Guards exist on **clauses only**: `name pat* | guard, pat <- e = block`.
  Case arms have none. A guarded clause never counts as covering, so a
  function needs an unguarded last clause (V1-SEMANTICS §6, [is]).
- Coverage is Maranget usefulness in
  [compiler/Exhaust.hs](../compiler/Exhaust.hs): a non-exhaustive `case`
  or function is an error, and an unreachable arm is an error. Integer
  and string arms need a catch-all.
- A refutable `pattern = e;` in a block compiles and traps at run time.
  The message is an AST dump: `let pattern: no match; pattern was PCon
  "Cons" [PVar "h",PVar "t"]`
  ([compiler/Codegen/LowerTyped.hs](../compiler/Codegen/LowerTyped.hs):329).
  This is a [decide] in V1-SEMANTICS §6.
- Reserved words ([compiler/Frontend/Lexer.hs](../compiler/Frontend/Lexer.hs):42):
  `fn case of if then else Type Sig Struct use`. Neither `as` nor `when`
  is reserved.
- `@` in expressions is a path literal (`@/tmp/x.txt`, `@Model.field`,
  Parser.hs:240–248). In layouts it is a field offset (`f : T @off`,
  Parser.hs:566). It is unused in pattern position.
- `==` already works on user ADTs, including those with payloads.
  `<` / `<=` / `>` / `>=` are `Int` and the float widths only
  (V1-SEMANTICS §5). There is no type class (`std/order.fpr`:7).
- Linearity: `_` may not discard a linear value; a record pattern must
  bind every owned field; a refutable pattern guard may not discard a
  linear result ([compiler/Frontend/Linearity.hs](../compiler/Frontend/Linearity.hs):279–316).
  A pattern is irrefutable only if it is a variable, `_`, a record, a
  tuple of irrefutable patterns, or a `Sig` parameter — not a
  constructor, even of a one-constructor type.

Sol uses this same frontend. The Sol evaluator and the native lowering
both walk `SCase` / `SPat`.

## A. Patterns

### Or-patterns: `p1 | p2 -> …`

```fpr
airWing (Wing | Scout | Interdictor | AngelWing) = True.
airWing _ = False.

case ev of
    Key (Left | Right) -> move ev
  | Key (Up | Down) -> climb ev
  | _ -> ev.
```

That replaces Int-membership lists such as
`airWing id = id == 13 or id == 36 or id == 53 or id == 73`
(terra-ii `src/cards.fpr`:92) and the same shape at `:96` (`antiAir`) and
`:97` (`infantry`, a 29-element list). A lower-bound heuristic on
adjacent clauses that share a RHS found about 13 such pairs across 8
functions in terra-ii, 11/6 in `std`, and 16/8 in `examples`.

**Rules.**

- `|` in a pattern is or, loosest of the pattern operators, right-associative:
  `p :: q | r` is `(p :: q) | r`. Parenthesize to write `p :: (q | r)`.
- It lives inside `pattern'`, so it does not steal the `|` that separates
  case arms: `case x of A | B -> 1 | C -> 2` is two arms, the first an
  or-pattern.
- Nested or-patterns are allowed, including under constructors and in
  tuples: `Some (A | B)`, `(n, Red | Blue)`.
- Every alternative binds **the same names at the same types**, in any
  order. `_` binds nothing. `A x | B y` and `A x | B` are errors.
- Exhaustiveness and redundancy use the existing usefulness relation by
  expanding an or-pattern to one matrix row per alternative (Maranget).
  `A | A` is redundant; `A | _` makes the first alternative useful and
  the second a catch-all; `_ | A` makes `A` unreachable.
- After expansion, no new runtime form is required.

**Linearity.** Each alternative is checked on its own. The body sees one
environment: the common names, each used once. A linear name bound by
the or-pattern is consumed in the body exactly as in a single arm.

### As-patterns: `pat as name`, not `name @ pat`

```fpr
case xs of
    h :: t as all -> (h, all)
  | Nil -> (0, Nil).
```

**Why this spelling.** `@` already means a path literal and a layout
offset. Teaching a third meaning, only in patterns, is the worse
conflict. `name @ pat` would parse unambiguously in pattern position
(`@` is unused there today) but would make `@` mean three things.
`as` is the ML/OCaml/Rust spelling and reads as “this pattern, also
known as”.

**`as` must not become a reserved word.** It is already a common
parameter and pattern name: `attrsOf as` (`std/view.fpr`:140),
`WCon n as` (`core/prelude.fpr`:147, `std/json.fpr`:399,
`std/live.fpr`:535), `a :: as` (`std/view.fpr`:953),
`compareParts as bs` and `fn as ->` (`tools/publish-release-index-core.sol`:62–71),
`as = Sys.args Unit` (`tests/base/args.fpr`:11). Reserving it would be a
wide, pointless break. Parse `as` as a contextual keyword only in
pattern position, after a pattern and before a lowercase name (or `_`).
`as` remains a legal identifier everywhere else, including `fn as ->`.

`when` is not used as a binding in the tree (only in English comments),
so it may be reserved if that is simpler than a contextual keyword.

**Rules.** `pat as x` binds `x` to the value that matched `pat`, and
also the names inside `pat`. The as-name is the whole value, not a copy
of a field. `pat as _` is allowed and is just `pat`.

**Linearity.** On an unrestricted value this is a copy of a name, as
today's `y = xs; h :: t = xs` would be if the let were legal. On a
linear value, the as-name and the subpattern names alias the same
owner, so they may not both be used: either name the whole and leave
subpatterns as `_` / irrefutable non-binding, or take it apart and do
not use the as-name. Using both is “used 2 time(s)”, same family as
record update on an owned record
([2026-11-10-RECORD-UPDATE-OWNERSHIP.md](2026-11-10-RECORD-UPDATE-OWNERSHIP.md)).

### Case-arm guards: `when cond`

```fpr
case n of
    k when k > 0 -> k
  | 0 -> 0
  | k -> 0 - k.
```

**Why `when`, not `|`.** Clause guards already use `| cond =`. Case arms
already use `|` to separate arms, and or-patterns will use `|` inside a
pattern. A second `|` after the pattern (`A | x > 0 ->`) is therefore
ambiguous with `A | B ->`. `when cond` sits between the pattern and
`->` and does not clash.

`cond` is a `Bool` expression. Names bound by the pattern are in scope.
Several conditions are written `when p x and x > 0`, or two `when`s is
refused — one `when` per arm, the condition may use `and` / `or`.

**Exhaustiveness.** A guarded arm does **not** count as covering, even
when its pattern is a complete constructor or `_`. A `case` (or
function) whose remaining constructors are only under `when` is not
exhaustive and needs an unguarded arm. This is the same rule clauses
already have (V1-SEMANTICS §6). A guarded arm can still be unreachable
because of its *pattern* (a later `A when …` after an unguarded `A`).
The checker does not try to prove the Boolean, so two arms
`n when n > 0` and `n when n <= 0` still need a third, unguarded arm.

**Falling through** (fixed 24 December). A failed guard goes on to the arms
after it as if the guarded arm were not there. Three things follow, and each
was wrong before, natively and in Sol:

- The later arms see the names from outside the `case`, not the failed arm's.
  `case s of Bar x when x > 5 -> x | _ -> x` answers the *parameter* `x` for
  `Bar 3`; it answered 3.
- An unguarded arm before a guarded one counts as covering. `Dot -> 0` followed
  by `Bar v when v > 0 -> …` was reported as "no arm matches `Dot`".
- The arms after a guard are compiled once, whatever number of guards lead to
  them. Each guard used to double them: ten guarded arms took 22 seconds.

Tests: `tests/conformance/case-guards*.fpr`.

**Linearity.** Reuse the clause-guard rules (Linearity.hs:279–294): a
guard may be retried on fallthrough, so it may not use a linear
variable, and a later failing guard may not discard a newly bound
linear value. Write an explicit `case` when the scrutinee is owned and
the guard might fail; a `case` with `when` on an owned value is refused.

### Refutable block lets: a compile error

Today:

```fpr
f xs =
  h :: t = xs;
  h.
```

compiles, and at run time with `xs = Nil` panics with the AST dump
above. The same trap waits behind `Ok v = r;`, `Some x = o;`, and any
constructor of a multi-constructor type.

Approximate occurrences of a block let on `Some` / `Ok` / `Err` / `::`
(a lower bound; not every one is a trap waiting to happen): qos 87
lines in 34 files, examples 34/13, std 23/13, printer 16/7,
newstorygame 2, inventory 2, terra-ii 1, grapher 1, tests 5.

**Proposal.** A `pattern = e;` in a block is accepted only when the
pattern is irrefutable. Otherwise it is a compile error, with a rewrite
in the message, not a runtime panic. This is **breaking**, so it lands
before the 1.0 freeze (see the plan below). It closes the [decide] in
V1-SEMANTICS §6.

**Irrefutable** means: a variable, `_`, a record, a tuple or as-pattern
of irrefutable patterns, a `Sig` parameter, **or** a constructor of a
type that has exactly one constructor, with irrefutable fields. The
last clause is a small widening of today's linearity predicate, so
`Card i n co a d g dr k s = cardOf id;` (terra-ii `src/cards.fpr`:90)
and other single-constructor unpacks stay legal.

**Migration.** The error names the pattern and offers the `case`:

```text
refutable pattern in a binding: h :: t
  write: case xs of h :: t -> … | Nil -> …
```

Do not insert a hidden `case` that traps: that would keep the silent
failure, only with a nicer message. Call sites that meant “this is
always `Ok`” write the `Err` arm (or `Result.expect`, if that helper
lands). A warning ships first so the qos / examples / printer sites can
move before the error is turned on.

### Tuple and irrefutable lambdas: `fn (a, b) ->`

Briefly: `fn` takes an irrefutable pattern, not only a name or `_`.
`fn (a, b) -> a + b` and `fn {x, y} -> x` parse and are exhaustive.
`fn (Ok x) ->` is refused (refutable, and a lambda is one clause).
Write `fn r -> case r of Ok x -> … | Err e -> …`.

This removes the workarounds at
`tests/check_posix_embed.sol`:37 (`fn pair -> (mode, expected) = pair; …`)
and `examples/todo.fpr`:51 (`fn p -> case p of (_, t) -> t`). It is
additive. `fn _ ->` already works.

## B. Payload-free enums and tables

The type system already has ADTs and exhaustiveness. Apps still encode
enumerations as `Int` because an ADT cannot be ordered, turned into an
index, or listed. Then a table is a long clause list with a catch-all,
and a typo becomes a silent default.

Evidence, all approximate:

- `field ==` / `!=` a small integer literal: terra-ii 217 lines in 26
  files, newstorygame 62/5, inventory 24, printer 20, examples 48.
- terra-ii `src/cards.fpr`:88, `cardOf k = Card k "?" 99 0 1 0 0 0 0`,
  after 65 literal clauses. Accessors are 9-ary unpacks (`cName` at :90
  through `cId` at :107). Role tests are Int lists (`airWing` at :92).
- `unitModel` in terra-ii `src/scene.fpr`:945 has 69 clauses and 18
  positional parameters, dispatching on a literal card id. About 12
  terra-ii definitions have ≥10 parameter tokens; qos has about 29.
- Empty slots are a sentinel, not `Option`: `noU = { id = 0 - 1, … }`,
  `alive u = u.id >= 0 and u.dead == 0` (`src/board.fpr`:16–22).
  `L.getWithDefault` appears about 45 times in terra-ii, `L.get` zero.
- newstorygame's cues are strings with a catch-all,
  `riff other = Sfx.pick` (`src/newstory.fpr`:50), so a misspelled cue
  plays a pickup sound. About 33 string-literal cue lists in that app.

### Derived `Eq` and declaration-order `Ord`

`==` / `!=` already work. For a type whose **every constructor is
payload-free** (`Color = Type (Red | Green | Blue).`), the compiler also
defines `< <= > >=` and a comparator, in declaration order:
`Red < Green < Blue`. A type with any payload (`Msg = Type (Ping Int | Quit).`)
does not get `<`; write an `Order` function, as today.

This is additive: those comparisons are a type error today. It does not
introduce type classes. The operations are ordinary builtins, specialised
the way `==` already is.

### `std/enum`

For the same payload-free types, and without new declaration syntax:

| Name | Type | Meaning |
|---|---|---|
| `Enum.all` | `List t` | constructors in declaration order |
| `Enum.count` | `Int` | `List.length Enum.all` |
| `Enum.toInt` | `t -> Int` | `0 .. count-1`, same order |
| `Enum.ofInt` | `Int -> Option t` | `None` out of range |
| `Enum.succ` / `Enum.pred` | `t -> Option t` | neighbour, `None` at the ends |

They are builtins (or compiler-provided bindings) that only type-check
when `t` is a payload-free ADT, in the same way `<` would. No `derives`
clause. `ofInt` and `succ` / `pred` answer `Option`, never wrap and
never trap.

A payload-free type then works as a `Map` key (`Map.empty Enum.compare`)
and as a roster index (`Enum.toInt`).

### Exhaustive tables, and a lint for `_`

Once roles and card ids are ADTs, a function such as `airWing` or
`roster` is just a function: miss a constructor and Exhaust already
refuses it. A `_` arm that cannot be reached is already an error.

The remaining hole is a **reachable** catch-all that hides a missing
constructor or a typo: `riff other = Sfx.pick`, `cardOf k = Card k "?"`.
Add a warning (a lint, not a hard error in the first release) when:

- a `case` or function on a payload-free ADT has a reachable `_` / bare
  variable arm, or
- a function has a catch-all clause after five or more leading
  integer-literal or string-literal clauses (the `cardOf` / `riff`
  shape, including today's `Int` ids).

Keep it a warning through 1.0 unless an amendment promotes it. An
explicit `_` that is there on purpose can be written with a comment at
the arm, or later with a dedicated name if one is wanted; the first
cut just warns.

### Newtype ids and a roster record

Language support does not rewrite terra-ii, but the intended pattern
is:

```fpr
CardId = Type (
    RepTruck | RepDepot | … | AngelEternal
  ).

Card = { id : CardId, name : String, cost : Int, atk : Int, def : Int,
         gen : Int, drain : Int, kind : Kind, soft : Bool }.

roster : CardId -> Card .
roster RepTruck = { id = RepTruck, name = "…", cost = 2, … }.
# …one clause per constructor, no catch-all; Exhaust enforces it.

airWing id = case id of
    RepWing | ImpWing | NetWing | AngelWing -> True
  | _ -> False.   # warned; better to list the ground constructors
```

Lookups go through `roster id` (a total function), not
`cName (cardOf n)` on a 9-ary unpack. Kind, side and zone become their
own payload-free types, so `targetOk m s c 3 tc`
(terra-ii `src/rules.fpr`:22) is `targetOk m s c HQ tc`, and
`sideOf m (1 - s)` cannot type.

`unitModel` (scene.fpr:945) should take a **record** of the fittings,
pose and colours it already threads as 18 parameters, plus `CardId`
(or the `Card` from `roster`), instead of a literal `Int` clause per
id. The 69 visual clauses can stay as a function of `CardId` without a
catch-all; growing a fifth faction then fails to compile until the new
constructors have a model, a name and a roster row.

Empty slots are `Option Unit` (or `Option Card`), not `id = 0 - 1`.

This is an application convention, not a language feature. The language
work is the Ord / Enum operations, or-patterns, and the catch-all lint
that make the convention cheap enough to use.

## Sol parity

The parser is already shared. Implementation must keep it that way:
new syntax in `Frontend.Parser` / `Frontend.Syntax`, then a desugar to
existing `SCase` / `SPat` so the Sol evaluator and the native lowering
do not each grow a matcher. Or-patterns become several arms with the
same body; `when` becomes an `if` with fallthrough to the next arm;
`pat as x` binds `x` to the scrutinee then matches `pat`;
`fn (a, b) -> e` becomes `fn t -> case t of (a, b) -> e`.

Each feature gets a conformance case that is required to pass on native
posix **and** Sol (the 0.18 goal of running the suite under Sol, and
V1-SEMANTICS' rule that a clause is only a rule once it has a test):

- `pattern-or` — nest, same-name rule, exhaustiveness, redundancy
- `pattern-as` — bind the whole and the parts; the linear refusal
- `pattern-when` — a guarded `_` does not make a `case` exhaustive
- `pattern-let-irrefutable` — `h :: t = xs;` refused (once it is an error)
- `pattern-fn-tuple` — `fn (a, b) ->`; `fn (Ok x) ->` refused
- `enum-ord` / `enum-all` — declaration order, `ofInt` out of range is `None`

A construct that works only natively, or only in Sol, is a bug, not a
quirk. The same `.fpr` fixture should run both sides, in the style of
`tests/fmath/strings.{fpr,sol}`.

## Breaking or not

| Item | Breaking? |
|---|---|
| Or-patterns, `pat as name`, `when`, `fn (a, b) ->` | No (additive) |
| Contextual `as` (not reserved) | No |
| Reserving `when` | Effectively no (no bindings of that name) |
| `<` / `Enum.*` on payload-free ADTs | No (those programs are a type error today) |
| Catch-all lint as a **warning** | No |
| Catch-all lint as an error | Yes — do not do this for 1.0 |
| Refutable block let becomes an error | **Yes** — before the 1.0 freeze |
| Treating one-constructor unpacks as irrefutable | No (widens what is accepted) |

## Implementation sketch

No new intermediate language if the forms desugar before Core.

1. [compiler/Frontend/Syntax.hs](../compiler/Frontend/Syntax.hs) — `POr`,
   `PAs`; case arms carry an optional guard (`SCase` becomes
   `[(SPat, Maybe SExpr, SExpr)]`, or a small `SArm` type).
2. [compiler/Frontend/Parser.hs](../compiler/Frontend/Parser.hs) —
   `pattern'` gains or and `as`; `arm` gains `when`; `lamParam` accepts
   an irrefutable `patAtom` / tuple / record. Contextual `as`: try
   `pattern as name` only inside `pattern'`.
3. [compiler/Exhaust.hs](../compiler/Exhaust.hs) — expand `POr` to rows;
   skip guarded arms when asking whether a wildcard is still useful;
   still report a guarded arm as unreachable when its pattern is.
4. [compiler/Frontend/Linearity.hs](../compiler/Frontend/Linearity.hs) —
   common names for `POr`; the either-whole-or-parts rule for `PAs`;
   reuse clause-guard checks for `when`. Widen `irrefutable` for
   one-constructor types, and use that predicate for block lets.
5. [compiler/Frontend/Desugar.hs](../compiler/Frontend/Desugar.hs) —
   expand to today's `SCase` / `SLam` before Infer-on-Core, the Sol
   bytecode, and [compiler/Codegen/LowerTyped.hs](../compiler/Codegen/LowerTyped.hs).
   Once refutable lets are errors, the `PErr "let pattern: no match;
   pattern was …"` path can go.
6. Infer only if a form is kept until typing (the same-names check for
   `POr` is a parser or a small post-parse pass; types of those names
   are Infer's).
7. `std/enum.fpr` is documentation plus re-exports of the builtins.
   The builtins themselves live next to `==` in
   [compiler/Infer/Builtins.hs](../compiler/Infer/Builtins.hs) and the
   runtime equality / compare path.
8. The catch-all lint is a new pass beside Exhaust, or a mode of it,
   emitting warnings. Conformance fixtures as above, listed in
   `tests/sol-checks/conformance.sol` and run natively and under Sol.

Walkers of `SPat` / `SCase` that must be extended if desugar is *after*
them: `Modules`, `Safety`, `Struct`, `StdBridge`, `sol-vm/Sol/Width.hs`,
`sol-vm/Sol/Main/Statements.hs`. Prefer desugaring early enough that
most of these stay unchanged.

## Open questions

1. Is contextual `as` comfortable in the Megaparsec grammar, or does a
   mid-pattern `as` identifier force too much `try`? If it is messy,
   the fallback is `pat @ name` in pattern position only (`@` is free
   there) — still not Haskell's `name @ pat`, so path literals stay
   uniquely prefix-`@`. Decide this at implementation, not here.
2. Should `fn (Ok x) ->` stay refused (this page's recommendation) or
   be a one-arm `case` that must be exhaustive, so only irrefutable
   patterns and complete single-constructor patterns pass?
3. Builtins for `Enum.all` / `toInt` versus a `Color = Type (…) with
   Enum.` declaration. This page prefers builtins and no new type
   syntax. A later amendment can add a declaration if inference of `t`
   in `Enum.all : List t` is too often ambiguous.
4. `succ` / `pred` at the ends: this page says `Option`. Wrapping would
   be quieter and worse.
5. Does `<` on a payload-free type live in the prelude (so `Order.int`
   style code writes `Red < Blue`) or only as `Enum.compare`? Prefer
   the operators, to match `Int`.
6. Promoting the catch-all lint to an error is left unset, and should
   stay unset through 1.0.
7. Record patterns still cannot nest (`{f, g}` binds fields only,
   V1-SEMANTICS §6). Out of scope here.

## Plan, against the 1.0 phases

Phases are those in the 1 December 1.0 assessment (0.18 pay the debts,
0.19 type the effects, 0.20 strings / widths / names, then freeze
candidates). This work does not replace Q3 / Q4 / Q2, and it does not
wait on them.

**0.18.** Land the additive syntax: or-patterns, `pat as name`, `when`,
`fn (a, b) ->`. Conformance cases on native and Sol (0.18 already runs
the suite under Sol). Warn, do not error, on refutable block lets and
on the catch-all lint. Existing apps keep compiling.

**0.19.** Land `<` / `Enum.*` for payload-free ADTs, with conformance
cases. Apps can start to move Int-coded roles onto ADTs; terra-ii's
roster is a good first migration but is not a language-repo change.
Keep the two warnings on.

**0.20.** Turn the refutable-let warning into an error; delete the AST
dump panic. Close the V1-SEMANTICS §3 / §6 [decide] rows for `fn`
patterns and refutable lets (and strike the stale “`fn` refuses `_`”).
Migration of qos (~87 sites), examples, printer and the rest belongs in
this window, with the rewrite in the diagnostic. The catch-all lint
stays a warning unless a later amendment says otherwise.

**Past 1.0.** Nested record patterns, a `derives` clause if one is
still wanted, and any promotion of the lint to an error.
