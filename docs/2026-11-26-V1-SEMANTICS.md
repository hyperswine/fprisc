# FP-RISC v1.0 semantics: first draft from the implementation (26 November)

Kind: **draft register**, to be kept current like the
[v1.0 core spec](2026-11-19-V1-CORE-SPEC.md), which it sits beside. The core
spec decides types, layers and the cleanup; it says nothing about the surface
language, evaluation, failure, modules or actors. This page starts those.

How to read it. Every clause carries one of three marks:

- **[is]** what the implementation does today, read from the code or shown by
  a small program. Proposed as the 1.0-rel rule unless someone objects.
- **[decide]** the implementation does something, but pages disagree with it
  or with each other, or the behaviour looks accidental. The owner decides.
- **[defect]** the implementation is wrong by its own rules. Fix, do not
  specify.
- **[decided]** the owner chose the rule (date given). It is the 1.0-rel
  rule whether or not the implementation follows it yet; the clause says
  which.

Apart from the **[decided]** clauses, nothing here is decided by this page. A clause becomes a rule when the owner
accepts it and it has a test (the conformance suite of core spec §5.5 stage 0
is `tests/conformance/`: 32 programs at `bb980031`, 8 December, not yet
mapped to clauses; each **[is]** clause below is a candidate case for it).

Evidence. Checked on 26 Nov 2026 against `main` at `f607eb59` plus the branch
`zero-cost-named-keys`, with `fpr 0.16.0-dev` on macOS arm64, posix, Base
profile. Other targets and Sol were not run. Sources are named by file and
function; line numbers rot. The alpha 2 contract, [SEMANTICS.md](SEMANTICS.md),
was the starting point: where it is still right it is restated here, and §11
lists where it is wrong ([Version names](2026-11-26-VERSION-NAMES.md) rule 3).

Amended 4 December 2026 for the effect syntax (§1 effect words, §2 rows,
§3 effect expressions, §8 rewritten), checked against `main` at `18d3c7fc`
(`fpr 0.19.0-dev`): `compiler/Frontend/Parser.hs` (`effectDecl`,
`effectOp`, the `Effect`/`Coeffect` formers, `sigClause`, `callbackParam`,
`getE`, `withE`, `performE`, `forwardE`, `exitE`, `handleE`, `stageE`) and
the Sol statement forms in `sol-vm`. The clauses added that day say so.

**Amended 8 December 2026** for the [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md),
against `main` at `bb980031`: §3 (`fn` `_`, case `when`), §5 (`String` is
bytes in 1.0; UTF-8-valid `String` is 2.0), §6 (or- and as-patterns,
refutable `let`, recursion budgets), §8 (trust list and 1.0 policy), §9
(module identity hash to BLAKE3), and the §12 checklist. The conformance
suite of core spec §5.5 stage 0 now exists as `tests/conformance/` (32
programs at that tip) and is not yet mapped to clauses.

---

## 1. Lexical structure

- **[is] Comments** run from `#` to the end of the line. There is no block
  comment. `#:` lines are comments to the compiler; build tools read them.
- **[is] Layout** is free: newlines and indentation mean nothing.
- **[is] A definition ends with `.`** that is not followed by a letter.
- **[is] Names.** A name starts with a letter; the rest are letters, digits,
  `_` or `'`. Lowercase first letter: values, functions, parameters, type
  variables, record fields. Uppercase first letter: constructors, types,
  module aliases. `A.b` with an uppercase head is a qualified name; `a.b` with
  a lowercase head is a record field access. `_` alone is the wildcard.
- **[is] A marked name** (since 25 December, audit N4) has one `_` before
  that first letter, or before a digit: `_go`, `_1`, `_Node`, `_M`. The mark
  says "not for use outside this file". It is a convention: nothing enforces
  it, another file may still write `M._go`, and there are no privacy
  modifiers. The mark does not count for the kind of a name: `_go` and `_1`
  are values, `_Node` is a type or constructor, `_M` a module alias. Two
  marks (`__x`) are refused, and so is `_` between the digits of a number
  (`1_000`). The helpers of `std` and of the prelude carry the mark
  ([marked names](2026-12-25-MARKED-NAMES.md)). `[test: names-marked,
  names-marked-twice, names-marked-digits, names-marked-freed]`
- **[is] Reserved words:** `fn case of if then else Type Sig Struct use`.
  `and`, `or`, `unsafe`, `measure`, `profile`, `deprecated`, `Layout`,
  `program`, `module` are words with a meaning in one position only and may be
  used as names elsewhere.
- **[is] `toString` is a reserved name** (since 25 December,
  [render resolution](2026-12-15-RENDER-RESOLUTION-INTENT.md) Q9). It is not
  a word of the grammar: a program may define it, and today it is an ordinary
  function that nothing calls for the program. A later version looks in scope
  for a `toString : T -> String` when a `T` is put into a string, so a
  definition that such a search would pick, a function of one argument to
  `String` at the top level or inside a body, gets a warning that names its
  type. The program is accepted and its output does not change. A function
  of that name with another shape is not warned about.
  `[test: names-tostring-reserved; tests/sol-checks/reserved-names.sol]`
- **[is] Effect words** (added 4 December). `perform`, `forward`, `exit`,
  `get`, `handle`, `with`, `managed`, `as`, `in` and `stage` are syntax only
  where the effects feature is on: a native file that declares
  `profile base, effects.` (or `unsafe base, effects.`, or gets the feature
  from `fpr.toml`), and every Sol file. Elsewhere `get`, `perform`, `forward`
  and `exit` are ordinary names, and `with`, `handle`, `stage`, effect and
  coeffect declarations and named-effect clauses are refused with "needs the
  effects feature". `Effect` and `Coeffect` are formers in declaration
  position only. The operation classes `txn`, `deferred`, `observe`,
  `compensable` and `irreversible` mean something only after `|` in an
  effect operation; `pure` and `trusted` only after `|` in a signature.
- **[is] Keywords match whole words.** Names such as `casesArg`, `ofTen` and
  `Typed` are accepted (case `lex-keyword-prefix`).
- **[is] Integer literals** are decimal. A `-` directly before a digit makes a
  negative literal, so `3 -1` applies `3` to `-1`. A `-` followed by anything
  else in prefix position is unary minus, looser than `^` and tighter than
  `*`. **Changed 30 December 2026:** a negative literal standing bare as the
  base of `^` reads as the spaced form, so `-2^2` is `-(2^2)`, the same as
  `- 2^2`; it was `(-2)^2`. `(-2)^2` is 4 (case `int-neg-literal-power`).
- **[is] Decimal `Int` literals are exact at any size** (case `int-exact-surface`).
- **[decide] No hexadecimal or binary literals** (`0x…` is refused with a
  message). Bit-level code writes decimal masks today.
- **[is] Float literals:** `1.5` and `1e3` are `F64`; a `d` suffix is `F64`,
  an `f` suffix `F32`. `1.` is the integer 1 and the terminator.
- **[is] String literals** are byte strings; a source character is its UTF-8
  bytes. Escapes: `\n \t \r \0 \{ \} \" \\ \xHH`. `{expr}` interpolates (§5).
- **[is] A string pattern** takes the same escapes and holds the same bytes, so
  it matches the string it is written like; an unknown escape is a parse error
  in both. A pattern does not interpolate: a brace is itself, with or without a
  backslash. (Until 22 December 2026 `"a\nb"` matched a backslash and an `n`,
  and a pattern with a non-ASCII character never matched in native code.)
  Cases `pattern-string-escapes`, `pattern-string-bad-escape`.
- **[is] Other literals:** `?name` and `??` are typed holes (a hole that is
  reached traps); `@path` is a path literal.

## 2. Top-level forms

Definitions may appear in any order.

| Form | Syntax |
|---|---|
| Value or function | `name pat* = block .` or, with guards, `name pat* \| guard, guard = block .` |
| Signature | `name : part -> part -> result .`, optionally `unsafe` after the colon and resource bounds after a `\|` |
| Type | `T a b = Type (A \| B x y).`; `T = Type Int.` is a new type whose constructor is `T`; `T … = Type 1 …` makes it linear (the `1` follows the former; the older `T 1 … = Type …` is refused with the rewrite) |
| Record shape | `P = Record { x : Int, y : Int }.` |
| Import | `A = use "path".` or `A = use "path#hash".` |
| Name alias | `T = M.T.` |
| Interfaces | `N = Sig { f : T -> U }.` and `N = Struct Sig1 { f = e }.` |
| Layout | `N = Layout { f : T @off }.` |
| File marker | `unsafe program.`, `unsafe module.`, `profile base.` (also `builtin`, `extbase`, `sol`), `deprecated "path".`; a feature list may follow the profile: `profile base, effects.` |
| Effect | `E = Effect { op : T -> U, op2 : T \| class }.`; the older `effect E { op : T -> U }.` is still accepted |
| Coeffect | `C = Coeffect T.`; the older `coeffect C : T.` is still accepted |
| Sol statement | `> e.` (a transaction), `>! e.` (immediate), `x = > e.` and `x = >! e.` (a statement whose result later statements use) |

- **[is] All clauses of one name form one function**, even when other
  definitions sit between them. Clauses of different arity are a type error.
- **[is] A signature part** is a type, `(v : T)`, or `(v : T | predicate)`.
  The predicate is a precondition (§7). `measure e` inside it is a
  termination measure. Trailing bounds are `work f <= e`, `alloc f <= e`,
  `live f <= e`, `size f <= e`. A malformed signature is a parse error.
- **[is] Effect and coeffect declarations** (added 4 December). An
  operation is `name : type`, optionally followed by its mutation class:
  `| txn`, `| deferred`, `| observe`, `| compensable (undo)` naming the
  operation that undoes it, or `| irreversible`
  ([mutation classes](2026-12-04-MUTATION-CLASSES-AMENDMENT.md) §13-15).
  Operations are separated by commas. The `Name = Former` forms and the
  keyword forms parse to the same declarations
  ([declaration syntax](2026-12-04-EFFECT-DECLARATION-SYNTAX.md) §8). A
  coeffect whose type is `Cap.Serial`, `Cap.Net`, `Cap.Proc` or `Cap.Fs` is
  a capability (Sol only).
- **[is] Contract clauses** (added 4 December) follow a signature's last
  part after `|`, like resource bounds: `| effect E, M.F` (effects it may
  perform; a lowercase name is an effect variable), `| coeffect C` (context
  it needs), `| pure`, and `| trusted pure` (believed, not checked;
  trust-listed modules only). `| effect IO` alone needs no feature. A
  callback parameter takes the same clauses inside its parentheses:
  `(a -> b | effect e)`, `(f : a -> b | coeffect c)`, `(a -> b | pure)`.
- **[is] Types:** application, tuples `(a, b)`, functions `a -> b`, records
  `{f : T}` and open rows `{f : T | r}`, `_` for a hole.
- **[is] A record's name stands for its fields.** Two records with the same
  fields are one type, and a literal with those fields is of it. A record that
  contains itself, also by way of other records, has no end and is refused where
  it is declared (23 December 2026). A recursive type needs a constructor:
  `Dir = Type (Dir { name : String, subs : List Dir }).` See
  [records that contain themselves](2026-12-23-RECURSIVE-RECORDS-AND-SOL-VECTORS.md).
  Cases `record-*`.
- **[is] `main`** is an ordinary nullary definition and the entry. If it
  answers an `Int`, the process exits with that value modulo 256; any other
  answer exits 0. Returning from `main` ends the program even if other actors
  are alive.
- **[is] Operators are not user-definable.** `(op)` is a name only in
  definition and signature position. A user function is written infix with
  backticks.

## 3. Expressions

Precedence, loosest first:

| Level | Operators | Associates |
|---|---|---|
| 0 | `fn x y -> block` | extends as far as it can |
| 1 | `$` | right |
| 2 | `\|>`  `\|>?`  `>>` | left |
| 3 | `or` | left |
| 4 | `and` | left |
| 5 | `==  !=  <  <=  >  >=` | none in effect (`1 < 2 < 3` is a type error) |
| 6 | `::` | right |
| 7 | `+  -` | left |
| 8 | `*  /  %` | left |
| 9 | `^` | right |
| 10 | `!` (index) | left |
| 11 | `` `f` `` | left |
| 12 | application | left |

- **[is]** `not` is a function. There is no `&&` or `||`.
- **[is] `if c then a else b`** is `case c of True -> a | False -> b`.
- **[is] `case e of p -> block | p -> block`.** An unparenthesised `case`
  inside an arm takes the arms that follow it. **Updated 8 December:** case
  arms may take a `when` guard (Patterns Slice 1, `46c08cbf`;
  [patterns design](2026-12-02-PATTERNS-AND-ENUMS-DESIGN.md)). Guards also
  exist on clauses. A guarded arm or clause never counts as covering.
- **[is] `fn x y -> block`.** Parameters are lowercase names, `_`, or a
  pattern that cannot fail: a tuple `(a, b)` (nested too) or a record
  `{x, y}`.
  **Updated 8 December:** `fn _` is accepted (conformance
  `lambda-wildcard`). The 26 November `[decide]` that `fn` refuses `_` is
  withdrawn as stale. **Updated 29 December:** the statement that `fn`
  refuses patterns was stale too. `fn (a, b) -> a + b` and `fn {x, y} -> x`
  run on native and Sol (conformance `pattern-fn-tuple`); a list pattern
  such as `fn [a, b] ->`, which can fail, is a parse error.
- **[is] A block** is `stmt; stmt; expr`. A statement binds: `name = e;`,
  `name params = e;` (a local function, §6), or `pattern = e;`. A bare `e;` is
  a statement when `e` is `Unit` (since 2 December 2026); discard any other
  value with `_ = e;`. Blocks appear in clause bodies, case arms, `if`
  branches, lambda bodies and parentheses. In a case arm, an `else` branch or a
  lambda body, a bare `e;` ends the arm, the branch or the lambda: there, put
  the block in parentheses or write `_ = e;`.
- **[is] Records:** `{a = 1, b = 2}`; update `{r | b = 2, p.q = 9}`; access
  `r.b.c`. **Lists:** `[a, b]`, `h :: t`. **Tuples:** `(a, b, …)` of any width.
- **[is] `spawn`, `send`, `receive`, `print` are functions**, not syntax.
- **[is] Effect expressions** (added 4 December; only with the effects
  feature, §1). Each starts where an application may start.
  - `perform E.op a b` performs operation `op` of effect `E` (or `M.E.op`
    for an imported one). Its arguments are terms, read up to `and`, `or`
    or `in`.
  - `forward E.op a b`, inside a handler arm, passes the operation on to the
    next handler out.
  - `exit v`, inside a handler arm, leaves the enclosing `handle` with `v`.
    It is refused in a lambda or a local function there, which it could only
    leave itself (24 December; conformance `exit-local-function`).
  - `handle E.op p q -> block | F.op2 r -> block in { block }` installs
    handlers for the body. An arm's parameters are patterns; the body is a
    braced block or an expression.
  - `with e as C in { block }` provides the value `e` as coeffect `C` to
    the body. `with managed e as C in { block }` does the same for a managed
    provider, which is acquired before the body and released after it.
  - `get C` reads coeffect `C` (or `M.C`) from the nearest `with`.
  - `stage "label" { block }` names a workflow stage. The label is a term
    and the body must be braced.

## 4. Evaluation

- **[is] Strict.** Every argument is evaluated before the call, used or not.
  A partial application evaluates the arguments it is given at once. A lambda
  body runs when the lambda is called.
- **[is] Left to right:** the function position, then the arguments in order;
  the operands of a binary operator; the elements of a list or tuple; the
  segments of an interpolated string.
- **[is] `and` and `or` short-circuit.** `a >> b` evaluates `a` then `b` and
  answers `b`. `a |>? f` is `case a of Ok v -> f v | Err e -> Err e`.
- **[is] A block runs its statements in order.**
- **[is, since 30 December 2026] Source order everywhere.** The whole rule
  is "left to right, as written": record fields are evaluated in the order
  they are written, in a literal and in an update (after the base record),
  and `a |> f` evaluates `a` before `f` (cases `eval-order-record`,
  `eval-order-pipe`). Decided 26 November 2026. Until 30 December the
  desugarer ran record fields in the order of their names, and `a |> f a2`
  ran `a2` first because it was rebuilt as `f a2 a`. No program in the
  suites depended on the old order. One gap: when a pipe's two sides both
  run something, the function side is judged by how many arguments its
  definition takes; a function whose definition the pass cannot see counts
  as running, which costs one binding and never changes the order.
- **[is] A nullary definition is evaluated at every reference.**
  `x = expr.` is a function of no arguments: naming `x` runs `expr`, each
  time, and nothing runs at program start. A definition whose body is an
  integer literal is replaced by the literal at its references
  ([nullary literal fold](2026-11-26-NULLARY-LITERAL-FOLD.md)); that cannot be
  observed.
- **[decided 26 Nov 2026] Nullary definitions split by purity.** A nullary
  definition whose body is pure is a constant: it may be evaluated once,
  folded, or evaluated at each reference, and a program cannot tell which. A
  nullary definition whose body has an effect is refused; write it as a
  function of `Unit`. There is no initialisation order and nothing runs at
  program start. *Not implemented, and it depends on the effect bit (core
  spec Q3), which is not designed.* Until Q3 exists the rule in force is the
  **[is]** clause above: evaluated at every reference.
- **[is, decided 23 Dec 2026] A constant that holds a linear value is the
  exception:** it is evaluated at every reference, also once the others need not
  be. Each reference makes a new value, which is used once (§10).
- **[is] Arithmetic** is as core spec §1: `Int` is exact; `/` and `%` are
  floored (`-7 / 2 = -4`, `-7 % 2 = 1`, `7 % -2 = -1`); a zero divisor traps.

## 5. Values: text, equality, order

### Text

- **[is] A `String` is a sequence of bytes.** Lengths and positions count
  bytes, positions start at 0, slices are half-open. `String.len "é"` is 2.
  `String.at s i` answers the byte and traps out of range. `String.sub s off len`
  clamps. `String.fromCode n` makes one byte and traps outside 0..255.
- **[decided 8 Dec 2026] In 1.0 a `String` is bytes**, as the `[is]` clause
  above. The 26 November decision that `String` is valid UTF-8, indexed by
  byte, with code points from explicit `String.codes` / `fromCodes` and
  arbitrary octets in `Bytes`, is **moved to 2.0** (D10;
  [goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.5). **1.0 must still
  ship a native `Bytes` type** for arbitrary octets, with one meaning on
  native and Sol. Native `Bytes` and `Utf8` landed 9 December with Sol's
  operations ([native Bytes](2026-12-09-NATIVE-BYTES.md)). `String` validity
  is not checked (`String.fromCode 233` is a one-byte string); `String.codes`/`fromCodes`
  work on bytes. `String.fromCode` makes a byte and slicing stays byte-based until
  2.0; their behavior under a UTF-8 `String` waits with D10 for 2.0.
- **[is] Interpolation** `"{e}"` renders `e` with the value printer:
  `True`; `[1, 2]`; `(1, a)`; `{a = 1, b = x}`; `B q 2`; `Some (Some x)`;
  `A (-1)`. Strings inside a structure are printed without quotes or escapes.
  A function prints as `<fn>`, an actor handle or `Vector` as `<type.id>`.
  `F64` prints up to 15 significant digits (`2.0` prints `2`).
- **[decide] The printed form is not a contract today** and cannot be read
  back (`[a, b]` may be two strings or one). 1.0-rel should say whether
  `print` output is stable, and name a round-trip form if one is wanted.
- **[is] Limits.** Printing a structure that holds a float is refused at
  compile time (format the float with `F64.str`). Hosted rendering grows to fit the full value, including nested fields,
  subject to available memory (15 December 2026 runtime bounds update).
- **[is] The empty text is in every text, at its start** (23 December 2026):
  `S.contains "" s` is `True` and `S.indexOf "" s` is `Some 0`. Sol did not
  find it before. Case `string-empty-search`.

### Equality

- **[is] `==` and `!=` are structural.** `Int` by value (small or big),
  `String` by bytes, tuples, records, lists and constructors field by field
  to any depth. Two values of different constructors are unequal.
- **[is] Identity types.** A function, an actor handle, a `Vector`, a device
  or a register is equal only to itself. `f == g` is false for two functions
  with the same body.
- **[is] Floats follow IEEE:** `nan == nan` is false, `-0.0 == 0.0` is true.
  A float field declared in a nominal type compares the same way.
- **[is] Structural equality refuses untyped float fields at compile time.**
  A tuple such as `(Int, F64)` is refused at the comparison or at the call
  that fixes a polymorphic comparison to that type. A nominal constructor
  with a declared float field compares by its declaration (cases
  `eq-float-structure`, `eq-float-polymorphic`, `eq-float-nominal`).
- **[is] `==` on a function is a compile error** (decided 30 December
  2026), natively and in Sol: a function itself, one in a tuple, a record or
  a list, and one given to a type as an argument (`Option (Int -> Int)`). A
  polymorphic definition that uses `==` is refused at the call that puts a
  function there. The compiler reads the type as written and does not open a
  named type, so a type that keeps a function in a field of its own
  (`SortedMap` and its ordering) still compiles. What `==` answers for that
  field is not specified: for one such value compared with itself the native
  build answers True and Sol False
  (conformance: `eq-function`, `eq-function-polymorphic`,
  `eq-function-named`).
- **[is] A hash map is not canonical under `==`;** use `HashMap.equal`.

### Order

- **[is] `<  <=  >  >=` are defined for `Int` and the float widths only.**
  Strings, tuples and `Bool` are a type error.
- **[is] Ordering other types** uses `std/order`: comparators are plain
  functions answering `Less | Equal | Greater`; `Order.string` is bytewise
  and a prefix sorts first. There is no type class.
- **[decide] `<=` on strings** is refused; the Sol review asks for it.
- **[is] Hashing** is `strHash` and `intHash`, deterministic and unseeded.
  There is no generic hash; mutable and fixed maps take `Int` or `String`
  keys.

## 6. Patterns and definitions

- **[is] Patterns:** `_`, a variable, a non-negative integer literal, a
  string literal, `Con p*`, `(p, q)`, `[p, q]`, `p :: q`, `{f, g}` (binds the
  named fields; cannot fail), `(s : SigName)`. **Updated 8 December
  (Patterns Slice 1, `46c08cbf`):** or-patterns (`p | q`) and contextual
  as-patterns (`pat as name`) are accepted. No negative literal, float, or
  pattern nested inside a record pattern.
- **[is] Clauses are tried in source order; the first match wins.** Guards
  are tried left to right; a guard is a Boolean expression or `pat <- e`,
  which binds for the later guards and the body. A failed guard falls through
  to the next clause or arm, which sees none of the names bound by the failed
  one (24 December for arms; conformance `case-guards`).
- **[is] Coverage is checked at compile time and is an error.** A `case` that
  does not cover its type is refused; integer and string arms need a
  catch-all; an arm that cannot be reached is refused. The clauses of a
  function must cover their arguments; a guarded clause never counts as
  covering, so a function needs an unguarded last clause. **Since 30
  December 2026** a clause that the unguarded clauses before it already
  cover is refused too, as an arm is (case `clause-unreachable`); it was
  accepted and never ran. In both, an arm or clause made only of names and
  `_` after full coverage is let through: an actor's `receive` needs that
  arm for the messages its static type does not name, and clauses follow
  the same rule so that there is one.
- **[is] A refutable pattern in a block is a compile error** (decided
  8 December 2026, the rule of the
  [patterns design](2026-12-02-PATTERNS-AND-ENUMS-DESIGN.md)). `h :: t = xs;`
  is refused, native and Sol, with the constructor it does not match and
  the `case` to write; only an irrefutable pattern is accepted there (cases
  `pattern-let-refutable`, `pattern-let-irrefutable`). It compiled and
  trapped on an empty `xs` before.
- **[is] Local definitions** capture the names in scope when they are made.
- **[decided 5 Dec 2026] A local function binds its own name; a local value
  does not.** `go n = ...;` and `go = fn n -> ...;` are functions: `go` inside
  is a recursive call, whatever else is called `go`. Any other right side is a
  value, and its own name there is the previous meaning of that name: an
  earlier local, a parameter, a top-level definition or a primitive
  (`e = e + 1`). With no previous meaning, the right side may select a function
  that calls itself (`if up then (fn n -> go (n - 1)) else ...`), and any other
  use of the name is refused. *Implemented* ([step
  1](2026-12-05-PIPELINE-STEP-1.md); the lambda form again since 22 December).
  Cases `local-own-name`, `local-value-rebind`, `local-selected-recursion`,
  `local-value-self`.
- **[is] Every check and every host uses that rule** (since 22 December 2026).
  In a module, `base = base + u` reads the module's own top-level `base`, as in
  a root file. `print = print "x"` is a call of the primitive to the purity
  checks (§8), and `half = half 0` a call of the function to the precondition
  check (§7). A local function that calls itself runs the same in the Sol REPL
  and under `# sol:notypes` as in a script. Cases `local-value-in-module`,
  `purity-own-name`, `precond-own-name`; Sol checks `sol-session-functions`,
  `game-view`.
- **[is] A local function may have guarded clauses** ([27
  November](2026-11-27-LOCAL-GUARDS.md)): consecutive clauses of one local name
  are one function, up to the first clause without a guard. Each clause has its
  own parameter names, as at top level: another clause may give them to other
  parameters, or use them for something outside the function (since 23 December
  2026; the names were mixed up before). Cases `local-guards`,
  `local-clause-names`, `local-clause-repeated-name`.
- **[decide] Shadowing is silent,** for a local, a parameter and a top-level
  name alike (Sol warns on shadowed prelude names since `1b1072b2`).
- **[is] Recursion must be accounted for.** Every function in a recursive
  group needs a verified `measure`, or an `unsafe` signature, or the file is
  marked `unsafe program.`/`unsafe module.`. A missing marker is a compile
  error; a caller of a marked function needs the marker too, unless the
  callee is in the prelude or an approved library. A measure is verified
  structurally (a strict subterm) or linearly (a decrease of at least 1 with
  a floor of 0); a measure that cannot be verified is an error.
- **[is] A measure is over parameters, not over spellings** (since 22 December
  2026). A name of the measure means the parameter at that position of the
  signature. Where an arm, a lambda, a guard pattern or a local binds the name
  again it means the new value, and a recursive call that uses it there is
  refused. A clause may name its parameters differently, but may not give the
  measure's name to another parameter. Calls in guards are checked too, and an
  earlier clause says something about the next one only when its guard is a
  single comparison. Cases `measure-*`.
- **[is] Recursion inside a block counts.** A local function can carry neither
  a measure nor a signature, so the top-level function around a recursive one
  needs the marker, `main` included. That holds for `go n = ...`, for a lambda
  bound to a name, and for a lambda that a branch or a block selects. A value
  that uses the name of the function around it, or of an unsafe function, is a
  call of that function (`loop = loop (n + 1);` inside `loop`). (The first form
  since 26 November 2026, the others since 22 December.) `fpr stdcheck` does
  not certify such a function: it is outside the checkable fragment, an error
  for a signed `Int` function and a note for any other. Cases `safety-local-*`,
  `codata-hidden-own-name`.
- **[decided 8 Dec 2026] Recursion budgets are 1.x additive.** 1.0 keeps
  the `[is]` rule above (a verified `measure` or `unsafe`). The 26 November
  outline that unproved recursion would be budget-checked by default in
  Base ([recursion budgets](2026-11-26-RECURSION-BUDGETS.md)) is deferred;
  *not implemented.*
- **[decide] Two checkers, two rules.** An ordinary compile accepts an
  `unsafe`-marked recursion; `fpr stdcheck` refuses any recursion without a
  verified measure and treats a name containing "unsafe" as the marker.
  1.0-rel needs one definition of "safe" (core spec §2 layers depend on it).

## 7. Failure

- **[is] A trap ends the actor it happens in, with a reason.** In the main
  actor the program prints `[ERR] reason` and
  `*** FPRISC PANIC [actor 0]: reason ***` on standard error and exits 1;
  output already printed stays. In a spawned actor it prints
  `[ERR] actor failed: reason`, the actor ends, anyone waiting on it gets
  `Err "dead actor: reason"`, and the program goes on.
- **[is] A broken runtime invariant ends the whole program** from any actor
  (for example receiving on another actor's handle).
- **[is] What traps:** a zero divisor; `error "msg"`; a failed precondition;
  an index out of range (`!`, `String.at`, `Vector.get`, `Vector.set`), which is
  a failed precondition (see the clause on indexing); `String.fromCode` outside a byte; a
  float that does not fit an `Int`; a typed hole; the stack reaching its ceiling (1 GiB); the heap
  exhausted; a render over 4096 bytes. A non-exhaustive match is not among
  them: it does not compile.
- **[is] Exhaustion** ends a confined process with a budget reason, panics in
  the main actor, and fails any other actor.
- **[decided 26 Nov 2026] Preconditions, by layer.**
  1. A precondition the compiler proves costs nothing at run time.
  2. A precondition that is decidably false is refused in every layer
     (`1 / 0` does not compile). False where it is reached: a branch that a known
     value switches off asks for nothing (case `precond-dead-branch`).
  3. In **Builtin** and in **bounded units**, an unproved precondition is
     refused: no run-time check is inserted, so no precondition trap is
     reachable there and none has to be counted in a bound.
  4. In **Base and above**, an unproved precondition compiles to one
     run-time check that traps at the call site with the caller named, and
     the compiler reports it.

  This replaces the two older answers: [failure modes](2026-11-10-FAILURE-MODES.md)
  ("refused everywhere, never a run-time check") and the compiler's
  behaviour ("a run-time check everywhere, `1 / 0` compiles"). *All four are
  in the compiler;* rule 3 since 24 Dec
  ([proved preconditions](2026-12-24-PROVED-PRECONDITIONS.md)). A bounded unit
  is a function that a `budget` line of a manifest names; no syntax declares
  one. One gap: an index in Builtin keeps its run-time guard until the clause
  on indexing below is settled.
  [Division guard costs](2026-11-26-DIVISION-GUARD-COSTS.md)
  proposes a further gate inside rule 4 for a check that stays in a hot
  loop; it leaves `1 / 0` open, which rule 2 now settles.
- **[is] Cleanup when an actor ends:** its received messages are released and
  its mailbox is drained.
- **[decide] Resources are not cleaned up.** A `Handle` is an `Int` with no
  finaliser, so a file or socket owned by an actor that traps stays open. A
  path that ends in `error` owes nothing to the linearity check. 1.0-rel
  needs a rule for linear values on failure (the reflections page asks the
  same).
- **[decided 15 Dec 2026] Indexing has a precondition** (Jack). An index
  that is provably out of range (`[1, 2] ! 5`) is refused at compile time.
  Any other index is guarded at run time, and the guard raises a **runtime
  error rather than trapping**. **The first half is built** (25 Dec): the
  facts on the way to an index settle it as they settle any precondition, so
  one they put outside is refused and one they put in range is not checked.
  **[is] The other half, decided 25 Dec 2026 (the owner):** an index that
  nothing proves is a failed precondition like any other. The operation
  tests it and `fpr check` lists it; a miss ends the actor that asked with
  `precondition violated: String.at requires (i >= 0 and i < 3), got i=5`,
  in the same words on both hosts (the reason does not name the function:
  that cost a second test); `std/string`, `std/vector` and `std/list`
  have a `get` that answers `Option` instead
  ([decision](2026-12-25-INDEXING-DECISION.md); case `precond-index-open`).
  **[differs] Builtin does not refuse an unproved index yet** (rule 3): the
  prelude and the std modules it compiles hold 139, listed in `std/open-indexes.tsv`, whose
  count may only fall. **Decided 25 Dec 2026 (Jasen): 1.0 ships so.**
- **[decided 25 Dec 2026] The facts that may refuse a program are frozen at
  1.0** (Jasen), for every precondition and not only an index. They are: a
  literal or a constant known when compiling; the tests on the way to the use
  (`if`, guards, the arms of a `case`, the left side of `and` and `or`); the
  function's own stated preconditions; and a length that is known or kept
  under a name. A later 1.x compiler may use more facts to drop a run-time
  test, and never to refuse: a program that 1.0 accepts, every 1.x accepts.
  The list is what the prover reads today
  ([what the prover knows](2026-12-24-PROVED-PRECONDITIONS.md)). No test
  holds a later prover to it yet.
- **[is] Diagnostics go to standard error,** all of them, and the tool exits 1
  (decided 15 Dec 2026, Jack; built 24 Dec). The checker's notes (`use:`,
  `precond:`, `linear types:`) are diagnostics too, so a refusal leaves
  standard output empty. Standard output is for the program's and the tool's
  own results: a finished compile's log, and the reports a flag asks for
  (`--cost`). `--editor-json` is the exception: standard error carries its
  JSON, so the text for people goes to standard output. The
  `refusal-streams` and `conformance` checks hold this
  ([pre-1.0 audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md) N2).

## 8. Effects and trust

- **[is] Types carry no effect; contracts do** (amended 4 December; until
  then this clause read "Types carry no effect", and core spec Q3 was
  undesigned). `print`, `send`, `receive` and file operations are still
  ordinary functions, and an inferred type says nothing about effects. A
  signature may now state a contract (§2): the named effects and coeffects a
  function needs, or `| pure`. `| pure`, `| trusted pure` and `| effect IO`
  are default language; named effects and coeffects are checked where the
  effects feature is on. Contracts are inferred for functions without one;
  library exports must declare them
  ([scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md) §8). For what
  a contract-level check does not see (aliases, stored functions, raw I/O
  not routed through an effect), see
  [Q3 and the effects work](2026-12-03-Q3-PURITY-AND-EFFECTS.md).
- **[is] One purity check exists:** the `view` of a `std/game` app may not
  reach a listed effectful primitive or foreign name. The list in
  `Compiler/Compile/Support.hs` is the only enumeration of effectful
  primitives, and it omits `heapUsed`, `Sys.memStats`, `Sys.memInfo`,
  `Sys.arena`, `Sys.loop`, `drop`, `keep` and `arcLive`.
- **[is] `unsafe` means "the compiler cannot bound this recursion".** It says
  nothing about memory. `Mem.*`, `Addr.*` and `CPU.*` carry no marker.
- **[decided 8 Dec 2026] The trust boundary** is a named transitional
  policy, not a proof: `approvedLibraries` in `compiler/Safety.hs`. At
  `bb980031` the list has **98** paths (84 `std/`, 14 `sol/lib/`); the
  earlier figure of 88 on this page was stale. Three hash-map primitives
  are usable by one std file only. **1.0-rel** requires an explicit
  `unsafe` signature on every unsafe function (no hidden unsafety in std),
  stale markers removed, a **published shrink target**, and a named owner
  of entry and exit
  ([goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.6). The target and
  the owner were published on 25 December. **[is] 25 Dec 2026:** the list has
  **3** paths (`std/list.fpr`, `std/live.fpr`, `std/vector.fpr`), which vouch
  for 8 `unsafe` functions and four `| trusted pure` contracts; until that day
  it had 104, every std module among them. The prelude is
  trusted without being listed (58 `unsafe` functions), and a platform may add
  its own list (`core/trusted-modules.txt`). `std/trust.tsv` says what comes
  through the list and the prelude, and `trust.sol` holds it, so a new
  `unsafe` function in a trusted file fails a check. The owner (Jasen) and the
  target (3 entries at 1.0-rel) are published in
  [2026-12-25-TRUST-LIST-TARGET.md](2026-12-25-TRUST-LIST-TARGET.md), decided
  25 December, and the list has those 3 entries since the same day.

## 9. Modules

- **[is] `A = use "spec".` resolves** `spec.fpr` relative to the importing
  file; then under the toolchain home (`FPR_HOME`, or the directory of the
  `fpr` binary); then under each `FPR_PATH` root. Cycles are refused.
- **[is] A pin `use "name#hash".`** accepts the file found that way only if
  its hash is the pin. Otherwise the committed copy
  `.fpr/store/<hash>.fpr` is used: looked up under the working directory,
  then the home and path roots. A missing or different module with no stored
  copy is an error.
- **[is] The hash** is 128 bits of BLAKE3, written `#b3:` and 32 hex digits,
  over the
  compiler's printout of the module's syntax tree with positions removed
  and each `use` replaced by the hash it resolved to. So it covers the
  module and everything it imports; comments and spacing do not change it.
  The 8 December decision to replace FNV-1a-64 landed 9 December: a
  16-digit pin is refused with the migration command `fpr repin`
  ([goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.8;
  [BLAKE3 module hash](2026-12-09-BLAKE3-MODULE-HASH.md)).
- **[is] A module's identity is its hash.** A type is `T@hash`: two versions
  of a module can be linked into one program, and their values do not mix
  (`cannot unify T@… with T@…`). Two files with the same hash are the same
  module. A module alias used as a value is its hash as a `String`.
- **[is] An import named as a built-in type does not hide the type.** After
  `Result = use "std/result".` (the line that module's header gives),
  `Result Int String` in a signature or a constructor's field is still the
  built-in type, and `Result.map` is the module's function. The same holds
  for `Option`. Natively this always held; Sol read the type as the module's
  when the import stood in a module, and refused it, until 25 December 2026.
  Case `import-named-as-builtin-type`.
- **[is] `fpr commit file`** stores the source under its hash and records
  `name version hash`. The same hash is a no-op; a signature that only grows
  is a patch; anything else is a major version and needs `--major`.
  `fpr pin` writes pins into a file.
- **[is] The built-in `List` takes its arguments in the order of `std/list`**
  (23 December 2026), natively and in Sol: the step of `List.fold` is
  `fn acc x -> ...`, and `List.take n xs` and `List.drop n xs` have the count
  first. Natively all three were the other way round. See
  [one argument order](2026-12-23-LIST-ARGUMENT-ORDER.md). Case
  `list-argument-order`.
- **[decide] What is frozen about the hash input?** BLAKE3, 128 bits, is
  collision-resistant, but the printout it covers is still the compiler's
  and can change when its syntax tree changes shape. The migration is
  documented in [BLAKE3 module hash](2026-12-09-BLAKE3-MODULE-HASH.md);
  what is frozen about the printout remains to be decided.
- **[decide] The store is found from the working directory,** not from the
  project or the importing file.
- **[decide] Deprecated std names** are rewritten for an unpinned `use` only.

## 10. Actors, linear values, memory

### Actors

- **[is] An actor** is made by `spawn f`, which answers its address, an
  `Actor q`; `f` receives the actor's own mailbox, a `Self q`, where `q` is the
  type of the messages it takes. `myself Unit` is the running actor, a `Me`. No
  message type holds a `Self`. (Since 13 December 2026,
  [typed actors](2026-12-13-TYPED-ACTORS-T4.md).) `kill a` ends an actor with the reason "killed".
  Sends to it are refused from then on. One that another core is running goes on
  until that core lets go of it, for the rest of its time slice or of a call into C.
  Its end is told after that, so nothing comes from an actor after its
  `Err "dead actor"` (25 December 2026, case `actor-stopped-is-silent`). An actor
  that had returned or failed by itself keeps that reason: a `kill` that comes later
  changes nothing (25 December 2026, case `actor-end-reason-stays`). In the same way one
  that was killed keeps that one, also when it fails before its core lets go of it (case
  `actor-stopped-reason-first`). An actor that
  stops itself ends there, with the same reason: nothing after its own `kill` runs,
  also when another stops it at that moment (25 December 2026, cases
  `actor-stops-itself`, `actor-stops-itself-twice`).
- **[is] `send a m : Result Unit String`** copies `m` into the receiver's
  mailbox and never waits. It answers `Ok`, or `Err "mailbox full"`,
  `Err "dead actor"`, `Err "message too large"`. Library code compares those
  strings.
- **[is] Mailbox.** Native `spawn` uses rings of 64 messages. Seven rings
  each serve one sender and further senders share an overflow ring. A
  dedicated ring can serve another sender once its sender has ended and the
  receiver has drained it. Selective receive still takes only the named
  sender’s messages (assurance replay `more-senders-than-rings`).
  Native `spawnCap` chooses fixed or growing rings. Initial sizes from 1
  through 2^20 round up to at least 8 and to a power of two. Sol’s mailbox
  is unbounded. A bounded group call that finds the native ring full may
  still observe the recipient’s death while retrying admission. If its
  deadline expires first, the request has not been queued (assurance replay
  `full-then-dead-before-admission`).
- **[is] Order.** Messages from one sender arrive in the order sent, however many
  senders there are and whichever of them end (case `actor-one-sender-order`).
  Across senders there is no order; `receive` takes from the senders' rings in turn.
- **[is] Receiving.** `receive me` waits for any sender. `receiveFrom me a`
  waits for one sender, forever if that sender ends. `receiveNow` answers
  `Err "empty"` at once. `receiveFromRes me a` answers `Err "dead actor"`
  (returned) or `Err "dead actor: why"` (failed or killed) when the sender
  has ended and its queued messages have been consumed. `receiveUntil me t` and `receiveFromUntil me a t` take an
  absolute deadline in milliseconds and answer `None` / `Err "deadline"`.
  Receiving on a handle that is not the current actor's ends the program.
- **[is] A message has the mailbox's type.** A `Reply r` in one is used exactly
  once: answered, passed on, or given up by name. An address whose type was lost,
  an `AnyActor`, gets it back from `check`, which compares the declaration the
  actor was registered with. (Core spec Q4, done 13 December 2026.)
- **[is] Only the call that made a request reads its answer** (25 December 2026).
  `ask`, `T.call` and the other calls of `std/typedactor` send a request that holds
  a `Reply r` and wait for the answer from the actor that has it. The answer is a
  message of its own kind: what the service sends its caller besides stays queued,
  in order, and an answer that comes after the caller stopped waiting is dropped. A
  request passed on (`T.passOn`) is awaited from the actor that has it now. When
  that actor ends first, the call answers `Err "dead actor"`, with the reason. Cases
  `typed-actor-answers`, `typed-actor-late-answers`, `typed-actor-answer-behind`.
  The new holder has the request before the caller is told of it. So when the one
  that passes it on is stopped in between, the caller hears of that end, and nobody
  waits for good. A request whose caller has ended is passed on and worked on all the
  same; only its answer finds nobody (case `typed-actor-pass-on-late`).
  `std/actor`'s own `call` answers with an ordinary pair `(id, r)`: a service of that
  kind must send its caller nothing else.
- **[is] Supervision** is a library (`std/supervisor`): one monitor per child
  waits on it, restarts by strategy, and fails itself past a restart budget.
  `std/actor` adds request and reply with deadlines.
- **[decide]** which of these are the 1.0-rel contract: the ring size and the
  error strings; fairness across senders; whether `receiveFrom` on a dead
  sender should fail instead of waiting; what Sol does (its mailboxes are
  unbounded, against core spec Q6).
- **[decide] The 0.15.0 release page names `Sys.waitInbox` and
  `Sys.receiveUntil`;** neither exists in this repository (the primitives are
  `receiveUntil`/`receiveFromUntil`; `Sys.waitInbox` is used by QOS). The
  v1.0 pages name `sendFrozen`; the code has `sendArc` only.

### Linear values

- **[is] A type declared with `1` after its former (`T = Type 1 …`, cases
  `decl-linear-mark`, `decl-old-linear`) is linear:** a value of it is used
  exactly once on every path. Zero uses, two uses, discarding with `_`, and branches
  that disagree are compile errors. A function that captures one is itself
  used once. Operations hand the value back
  (`Vec.len : Vector a -> (Int, Vector a)`). The right side of `and`, `or` or
  `|>?` may be skipped, so it uses up no linear value from outside it (case
  `linear-conditional`).
- **[is] The parameters of lambdas and local functions count too**
  (23 December 2026). `put w = free w + free w;` inside a function and
  `fn w -> free w + free w` are errors, as at top level. A function that takes
  any type and duplicates or drops it (`dup x = (x, x)`) takes no linear value
  there, whether it is called or passed on (`List.map dup boxes`). It asks the
  same wherever it is kept, given back or handed on: a record, a list, a
  structure, another function (`app twice hold`). See
  [linear parameters](2026-12-23-LINEAR-PARAMETERS.md). Cases `lin-local-*`,
  `lin-lambda-*`, `lin-kept-*`, `lin-given-*`, `lin-passed-*`,
  `lin-structure-*`, `lin-function-results`, `lin-result-closure`.
- **[is] A closure over a linear value that the function around it made is used
  once** (23 December 2026). `mk k = w = Box k; fn n -> free w + n` can be called
  any number of times, and each closure it gives back once, also where `mk` is
  handed to another function. Case `lin-made-closure`.
- **[is] A function known only by its type takes no closure that holds a linear
  value** (23 December 2026). The type of a parameter, or of a constructor's
  field, does not say how often a function calls what it is given, so
  `outer g = w = Box 3; g (fn n -> free w + n)` is an error. `g (Box 3)` is not:
  the type says what `g` takes. Case `lin-parameter-closure`.
- **[is] A `Vector 1 a` is linear whatever its elements** (23 December 2026).
  Natively, one of floats, or one built by a function for any element type, was
  plain data before: freeing it twice ended the program. Cases `lin-vector-*`.
- **[is] A `Vector 1 a` takes every value of `a`**, whichever came first
  (23 December 2026). Sol stopped at another constructor than the first
  element's. Case `vector-lin-any-constructor`.
- **[is] An Int in a linear vector has no largest value** either (23 December
  2026): `Vector.Lin.fromList [1, 2 ^ 70]`. Natively it stopped the program, or a
  compiled `map` gave other numbers. See
  [large Ints in linear vectors](2026-12-23-LARGE-INTS-IN-LINEAR-VECTORS.md).
  Case `vector-lin-large-int`.
- **[is] An Int key of a map has no largest value** (23 December 2026), in `Map`,
  `Map 1` and `FixedMap`. Natively a large one stopped the program, also in a
  fold over a `SortedMap`. See [large Ints as map keys](2026-12-23-LARGE-INT-MAP-KEYS.md).
  Cases `map-large-int-*`.
- **[is] `sendLinear`** moves a value to another actor without copying when
  it can, and consumes it in every case, including a refused send.
- **[is] Rendering, `drop` and `send` refuse a linear value:** `"{v}"`,
  `str v`, `print v`, `drop v` and `send a v` would each count as its one use
  and release nothing. The same holds where one of them is passed as a function
  (`List.map print boxes`). A path ending in `error` owes nothing (§7). Cases
  `lin-render`, `lin-str`, `lin-drop`, `lin-send`, `lin-primitive-*`.
- **[is] `==` and `!=` refuse a linear value** (23 December 2026):
  `Box 1 == Box 1` would be the one use of both and release neither. A function
  that compares values of any type (`same a b = a == b`) takes none there. See
  [comparison, statement results and constants](2026-12-23-LINEAR-COMPARISON-AND-RESULTS.md).
  Cases `lin-equal*`.
- **[is] The named result of a Sol statement holds no linear value**
  (23 December 2026). `x = > e.` runs once, and any later statement can use `x`
  any number of times.
- **[is, decided 23 Dec 2026] A linear value in a top-level constant is a new
  one at each reference** (§4). After `g = Box 7.`, `free g + free g` uses two
  boxes. Case `lin-constant-each-use`.
- **[is] The value of `main`, or of a statement with no name, may be linear.** It
  is dropped.
- **[is] A type is as linear as what its fields hold** (23 December 2026), with
  or without the `1`: after `Buf = Type (Buf (Vector 1 Int)).` a `Buf` is used
  once. What a function in a field takes or gives back does not count, nor what an
  actor's mailbox takes. See
  [fields and collections](2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md). Cases
  `lin-field-*`.
- **[is] A built-in takes no linear element that it would copy or lose**
  (23 December 2026): `Vector.Lin.get`, `set`, `dup`, `filter` and `free`, `xs ! i`,
  and the maps. A signature without a definition takes none for a type variable,
  since the type does not say that the value is used once. Cases
  `lin-elements-moved`, `lin-vector-get`, `lin-vector-set`, `lin-vector-free`,
  `lin-vector-persistent`, `lin-list-index`, `lin-map-value`, `lin-without-body`.

### Memory

- **[is] A program can read memory use:** `heapUsed` answers the bytes the
  current actor has taken, and `Sys.memInfo`, `Sys.memStats`, `Sys.stkStats`
  answer more. Their values depend on where the compiler placed regions.
- **[decide] "Memory is unobservable"** (core spec §2.1, ARC amendment) is
  therefore not true of the language as it is. Either those primitives leave
  the checked language (as `arcLive` does) or the claim is narrowed to "no
  program's result depends on it unless it asks".
- **[is] A received message lives until the end of the turn that received
  it:** a `Sys.loop`/`Sys.loopWith` step, the compiler-recognised receive
  loop, the end of a `Sys.arena`, `Sys.poolReset`, the actor's body
  returning, or its death.
- **[decide] "Turn" is defined by what the compiler recognises.** A
  hand-written receive loop it does not recognise holds every message until
  the actor ends. The ARC amendment rests the message-lifetime guarantee on
  "the turn boundary" without defining it.

---

## 11. Where the alpha 2 contract (SEMANTICS.md) is wrong today

| SEMANTICS.md says | Today |
|---|---|
| Reserved words include `unsafe`, `measure`; `if then else` not listed | §1 |
| Operators `&&`, `\|\|` | `and`, `or` only |
| "Precedence table: (write it down)" | §3 |
| "Overflow wraps silently today" | `Int` is exact |
| Strings: "(decide) bytes or code points"; "String indexing is one-based" | Bytes, zero-based (§5) |
| "Tuples up to 8" | Any width |
| `==` "gives up at depth 64 and answers equal" | No depth limit |
| A top-level block is a parse error | Only the parenthesised form is |
| `fpr.lock` is the tree's pin set; "the project's store" | No `fpr.lock` in the compiler; the store is under the working directory |
| `use` tries the importer's own suffix first | Only `.fpr` is tried by the native resolver |

Still right there, and restated above: definitions end with `.`; strict,
left to right; every block statement binds; clause groups and first match;
case coverage; `if` as sugar; float suffixes; record update; linear values
used once per path; `unsafe` and `measure`; pins.

## 12. What to do with this page

1. **Keep the closed defects covered.** The keyword-prefix and structural
   float-equality regressions are recorded in §1 and §5.
2. **Track implementation against the release criteria.** Native `Bytes`
   and BLAKE3 module identity have landed. See §5 for the 1.0 byte-string
   decision and §9 for the migration of old pins.
3. **Decide the remaining [decide] clauses.** The meaning of "safe" and
   the trust list (§6, §8) and the module-identity hash (§9) were decided
   in outline on 8 December; the shrink target and the list owner
   were published on 25 December
   ([2026-12-25-TRUST-LIST-TARGET.md](2026-12-25-TRUST-LIST-TARGET.md));
   the list was shrunk to it the same day. Open decisions include the
   hash-input stability guarantee (§9); the
   mailbox and ordering contract (§10); the store location; the smaller
   surface items.
4. **Turn each accepted [is] and [decided] clause into a conformance case** and run it on
   every target and on Sol; that is stage 0 of the core spec, and it is what
   will show where Sol and the other targets differ from this page.

Not covered yet: the type system (rows, refinements, `Sig`/`Struct`
conformance, generalisation), resource bounds and cost, the per-profile
restrictions, device and foreign code, Sol's transactions, targets and ABI,
and the toolchain commands.
