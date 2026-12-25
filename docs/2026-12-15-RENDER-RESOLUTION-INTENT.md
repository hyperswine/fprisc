# Render and equality resolution by a resolution profile: intent (15 December 2026)

Kind: intent. Nothing here is implemented: no compiler, runtime, Sol or test code changes in this page's PR. It scopes the real fix for the defect that [#200](https://github.com/hyperswine/fprisc/pull/200) only refuses, in the design Jack gave on 15 December. Facts about this repository are checked against `origin/main` at `d2cfc345` (#200 and #201 merged). Native behaviour was reproduced with the compiler built from #200's head (`73e24009`); the Sol output that predates #200 was reproduced with a build of `c77365b4`. Anything not run is marked **not probed**. The decisions for Jack are in §13; nothing in §11 starts until the ones marked **blocks** are made.

**Status (25 December 2026):** Q9 is built as recommended. A definition of `toString` that the search of §4.4 would pick (a function of one argument to `String`, at the top level or inside a body) gets a warning that names its type, natively, in Sol and in the editor. The program is accepted and prints what it printed. Held by `tests/sol-checks/reserved-names.sol` and the conformance case `names-tostring-reserved`. The rest of Phase 0 (the local render and `==` refusal, Sol's float format) and Phases 1 to 5 are not built.

Jack's words, which this page follows:

> string interpolation is meant to be quite simple and use something like row polymorphism and a resolution profile (the default profile is just a simple search based on most recently defined) to find some function toString : Int → String or the thing you're using. I.e. {toString : MyType → String | r} gets unified through the most recently defined scheme based on lexical scoping.

He does not want a `Show a =>` typeclass. "Interface" in this page means that: a requirement the compiler solves by searching names in scope. There is no class declaration, no instance declaration and no dictionary value at run time.

## 1. Goal and non-goals

**Goal.** A function that renders or compares a value of a type it does not know, such as `show x = "{x}"` or `same x y = x == y`, works for every type its callers use, floats included, with no crash and no run-time dispatch. A caller that has its own `toString` for a type gets it used. The cost is paid at compile time: each use at a known type becomes a direct call.

**Non-goals.**

- Not a general typeclass system. Only two requirements are in scope: render (`toString`) and equality (`==`). Ordering (`std/order` comparators) and hashing stay explicit, as [semantics §5](2026-11-26-V1-SEMANTICS.md) says.
- Not dictionary passing, not even as a fallback (§4.6).
- Not the explicit `Sig`/`Struct` mechanism of Q2, which stays as it is. It is the nearest existing thing, and §4.5 reuses its cloning.
- Not a change to what existing programs print: the derived render must be byte-identical to today's runtime render for every type that renders today (§10).

## 2. The defect

Rendering and structural equality read a value's shape from its header (the runtime calls this tid-directed). A float stored in a tuple, list or record field, or passed at a type variable, is raw IEEE bits with no header, and the runtime follows it as a pointer. The compiler closes each render site when it infers the enclosing definition, using the generic render, so a function polymorphic in the rendered type is closed with the one render that cannot handle a float.

Reproduced on `73e24009`. Before #200 the first three crashed natively with exit 139 (audit F1 and F2, reproduced on `c77365b4`), and so did the fourth before 27 November:

| Program | Today (after #200) |
|---|---|
| `show x = "{x}"`, then `print (show (1, 1.5))` | refused: "str/print in show reaches (Int, F64) here" |
| `p x = print x`, `q y = p y`, `q 1.5` | refused: "str/print in q reaches F64 here" |
| `print (List.map str [1.5, 2.25])` | refused: "str/print passed as a value at F64" |
| `eq x y = x == y`, then `eq (1, 1.5) (1, 1.5)` (the case `eq-float-polymorphic`) | refused (27 November rule) |
| `main = sh x = "{x}"; print (sh (1, 1.5)).` (**a local function**) | **still crashes, exit 139**, also built to a binary |
| `main = same x y = x == y; print "{same (1, 1.5) (1, 1.5)}".` (**local**) | **still crashes, exit 139** |

The last two are a hole in the refusal itself: [the 27 November page](2026-11-27-POLYMORPHIC-FLOAT-EQUALITY.md) says "a local polymorphic function's requirement is not passed through its own name. Only top-level definitions carry it." This page's design closes it (§4.2); a refusal-only fix is in Phase 0 (§11).

## 3. Where things stand in the code

| What | Where | Behaviour |
|---|---|---|
| A render site | `compiler/Infer.hs` `SStrI` (`newSite "str!"`, line 328) for each interpolation segment; the applied `str`/`print` case (line 357); `strvalue!` for `str`/`print` as a value (line 371) | one site per use, holding the operand's type |
| Site resolution | `resolveSites` (`Infer/Operators.hs:246`), run **once, after every definition is inferred and generalised** (`Infer.hs:810`) | one answer per site, not per instantiation of the enclosing function |
| `resolveStrSite` (478), `resolveEqSite` (446), `resolveStrValueSite` (511) | same file | F64/F32/I64/I32: a prim (`F64.str` …). A type holding a float: refused. A type with variables: recorded in `iStrNeeds`/`iEqNeeds` and left on the generic render |
| `checkFloatNeeds` (116), `checkEqInstances` (103) | same file | finds where the needing variables sit in the owner's type (`iDefTypes`), reads every recorded instantiation (`iEqInstances`) and refuses a float-holding one, passing a variable one on to the caller, until nothing new appears |
| Where the requirement lives | `Infer/State.hs` (`iEqNeeds`, `iStrNeeds`) | **in the inference session, keyed by owner name, not in the scheme.** `Scheme` is `Forall [Int] [Int] Type` (tvars, row vars); it has no place for one |
| Elaborated target | `Infer/Elaboration.hs:56-62` | `OpPrim ""` strips the marker, `OpPrim o` calls a prim, `OpGlobal g` references a global |
| Typed planning | `Frontend/Desugar/Typed.hs`: `planRenderer` (380), the `SStrI` case of `planExpr` (434-446) | accepts **only** `OpPrim` for a `str!` site; anything else is "interpolation derivation" corruption. `planExpr` defers a generated wrapper around a reference ("generated reference wrapper not yet migrated"), which is why #200 refused `str` as a value instead of eta-expanding it |
| Cloning | `Core/Typed/Specialize.hs`, run by `specializeCheckedSource` for every native build (`Compile.hs:239`); Sol's `TypedLower` consumes its `SpecializedSource` | clones a function for a known structure argument, drops the parameter and rewrites `s.f` to the direct global. Depth limit 32; a decline is an error |
| Type-directed instances | `Core/Typed/Monomorphize.hs` | whole-program clone per complete type, identity from `typeKey`. **Not in an ordinary build:** only for `--arc` and for Base units, and only for types its consumer admits; an expanding recursive type falls back to the tagged generic entry |
| User operators by type | `namedOpTargets` (`Infer/Operators.hs:62`) | for `+` etc.: every global named `<Struct>.<op>` whose first parameter has the site's type; **several candidates are an error**, "never a silent choice" |
| Hidden evidence, already shipped | `Compiler/VectorLayout.hs` (`StaticLayout` \| `ForwardLayout`), `OpDictionary`, `iVecPlans` | `Vector.Lin` layouts are resolved at a call and forwarded through callers: the same shape as this design, with a run-time descriptor argument |

Three facts shape the design:

1. **A polymorphic function is compiled once over tagged words.** There is no per-type copy in an ordinary build ([zero-overhead confirmation](2026-11-01-ZERO-OVERHEAD-CONFIRMATION.md)). Direct calls therefore need a **mandatory** clone, where today's cloning is optional.
2. **Resolution is per site, once.** A requirement needs a resolution per instantiation, so it cannot be a site answer; it has to be evidence at the call.
3. **Sol shares the checker and the typed pipeline** (`sol-vm/Sol/Infer.hs`: "one unifier, one row machinery, one operator-site resolver for every profile"; `Sol.TypedLower` takes the same `SpecializedSource` as the native driver and runs only the portable passes). Whatever clones must be a portable pass. `Monomorphize` is native-only today.

## 4. The design

### 4.1 A requirement is a deferred row constraint

A render or equality site whose operand type is still a variable `a` does not close. It adds a requirement to the enclosing definition:

```
show : a -> String        needs {toString : a -> String | r}
same : a -> a -> Bool     needs {(==) : a -> a -> Bool | r}
```

`r` is the rest of the definition's requirements, so `{toString : a -> String, (==) : a -> a -> Bool | r}` is one row, as in Jack's notation. Requirements are unified by name and type, so two sites at the same `a` add one field, and a site at `(a, Int)` adds `toString` at that tuple (resolved structurally, §5).

The row is **inferred, never written**. There is no `Show a =>`. This is the same inference the compiler already does in `iStrNeeds`; the change is where it is kept (§4.3).

### 4.2 It propagates through callers, at every definition

A call that instantiates `show` at a type containing the caller's own variable `b` adds the requirement at `b` to the caller's row. #200's bare case does this today (`q y = p y`). The new rule applies to **every generalised binding**, top-level and local, because the requirement is stored on the binding's scheme and not under the owner's top-level name. That closes the local-function crash of §2.

A requirement whose variable is not generalised (it belongs to an enclosing function) is deferred to that function, as ordinary type variables are.

### 4.3 Where the row lives

Two representations, one recommended:

| | Scheme gets a `needs` field | A hidden record parameter of row type |
|---|---|---|
| What it is | `Forall tvars rvars needs type`; the type is unchanged | `show : {toString : a -> String | r} -> a -> String`, the row is a leading argument |
| Cost | `Forall` appears 153 times in 46 files (`git grep`); most are patterns that ignore the new field | changes every arity: calling arities, `iLinSigs` (`replicate (hiddenCount n) LU` shows how many places already adjust for vector layouts) |
| After specialisation | nothing to erase | the parameter is dropped by the clone |
| Risk | a function that escapes specialisation has nowhere to take evidence from, so it must be refused (§4.6) | a hidden argument invites the dictionary fallback Jack does not want |

**Recommend the `needs` field**, with the evidence attached to calls (§4.4), not to the type.

### 4.4 Resolution at instantiation

At each instantiation of a binding with requirements, once the instance type is known, each requirement is solved by the resolution profile. The result is **evidence at that call**: one of

- a global to call (a user `toString`, a builtin such as `F64.str`, or a generated structural instance, §5);
- *forward*: the caller's own requirement, when the type is still a caller variable (the shape of `ForwardLayout`).

The **default profile** is Jack's: search the lexical scope for bindings named `toString`, most recently defined first, and take the first whose type unifies with `T -> String`. Equality uses the `(==)` member the prelude's `Eq` sig already names (`Eq = Sig { (==) : t -> t -> Bool }`, `core/builtin.fpr:39`), found as a struct's `<Struct>.==` global the way `namedOpTargets` finds `<Struct>.+`, so it needs no new name (Q5). If none is found, a built-in derivation is used (§5). Defaults the compiler provides are the bottom of the search, so a user definition always wins over them.

Details that have to be fixed (§13 has the questions):

- **Order.** Top-level definitions are inferred in dependency order (`sessionFlatSCC` over the SCCs, `Infer.hs`), not source order. "Most recently defined" has to be source position, so the scope needs an ordering the type environment (a `Map`, `TEnv`) does not have today.
- **Shadowing is silent** already ([semantics §6](2026-11-26-V1-SEMANTICS.md)), and a local definition "captures the names in scope when it is made". The profile follows both. This differs on purpose from operators, where `namedOpTargets` makes several candidates an error. A remark when a candidate is shadowed is cheap and does not change the answer.
- **The profile is a name.** 1.0 ships the default profile only. A non-default profile, if one is ever added, must be written in the module (so it is in the module hash, §8), as `profile base, effects.` is.

### 4.5 Which scope: call site, not definition site

The scope that applies is **the scope at the call that fixes the type**, which for a forwarded requirement is the outermost call that fixes it, not the intermediate callers'.

Why not the definition site of `show`: at its definition `a` is unknown, so only the candidates visible there could be offered, and a type defined later or in the application (the usual case: a library helper used on an app's own type) could never find its `toString`. A definition-site rule makes the feature useless for its main use.

The cost of the call-site rule, which has to be accepted knowingly:

- **Coherence.** The same `show` at the same type can render differently in two modules, if each has a different `toString` in scope. The behaviour is a function of (library hash, caller source), and the caller source is in the caller's hash (§8), so a pinned build is still reproducible.
- **Imports.** A `use` alias is qualified (`K = use "keys"; K.keyC`), so an imported type's `toString` is not in the importer's lexical scope unqualified. Without a rule, a library type's own `toString` would never be found. Operators already solve this by searching `<Struct>.<op>` in the whole environment (`namedOpTargets`). **Recommend** the same as the last step of the default search: after the lexical scope, `<TypeHome>.toString` for a nominal type, before the built-in derivation. This is a decision (Q3).

### 4.6 Specialisation: a direct call, a clone, no dictionary

Each use at a concrete type gets a **clone of the function with the evidence substituted**: `show#(Int,F64)` has `F64.str` and `Int.str` inlined as direct calls, and its requirement row is empty. This is the mechanism `Core/Typed/Specialize.hs` already has for a known structure argument (`getClone`: clone, drop the parameter, rewrite the member to the global). Forwarded evidence is resolved while cloning, the way `ForwardLayout` is.

Two properties are new and must be made explicit:

- **The clone is mandatory, not an optimisation.** Today a decline in `Specialize` is already an error (`specializeCheckedSourceWith` returns `Left`), but `Monomorphize`'s fallback to the tagged generic entry is not. For a function with a requirement the generic entry can exist **only** if it is never called with evidence; it must not be a fallback that renders a float wrongly.
- **What cannot be cloned is refused, not passed at run time.** These are the cases: polymorphic recursion whose type grows (`f x n = … f (x, x) (n - 1)` with a render), which hits the depth limit of 32 in `getClone` and `Monomorphize`'s expanding-type fallback; a requirement-bearing function exported through `--export` at a type variable (the C adapter needs a concrete type: write a concrete wrapper); and a function reached only through an unknown callee. The refusal names the requirement and the call (§9). A dictionary fallback would make the program run, and would lose the guarantee of this page.

The phase after cloning needs no change: a clone with a direct call to a global is an ordinary function. The one planning change is that `planExpr`'s interpolation case must accept a global target as well as a prim (§3, Typed planning).

## 5. Structural types: tuples, lists, records, constructors

The default profile's bottom step is a **derivation**, computed from the type once the type is known:

| Type | `toString` | `==` |
|---|---|---|
| `Int`, `String`, `Bool`, `Unit`, `I32`, `I64` | the builtin (prims such as `I64.str` exist) | the builtin |
| `F64`, `F32` | `F64.str`, `F32.str` | `F64.==`, `F32.==` (IEEE: `nan == nan` false) |
| tuple, list, record | the text semantics §5 fixes (`(1, a)`, `[1, 2]`, `{a = 1, b = x}`), each component by **recursive resolution** | component by component |
| a constructor type, including a type with parameters | `B q 2`, `Some (Some x)`, `A (-1)`: the constructor name, each field by recursive resolution at the field's declared type with the parameters substituted, parenthesised as a constructor argument | field by field |
| function, actor handle, `Vector`, device | `<fn>`, `<type.id>` | identity |

Consequences:

- **A user `toString` for a component is used inside a structure.** A `List MyType` renders each element with the user's function. That is a behaviour change only for a program that defined such a function, which is why the names must be reserved before the freeze (§12).
- **A nominal type that declares `F64` or `F32` fields** keeps rendering by declared width (`Reading 1.5 2`, `Sample (…) "s"` in `print-float-fields`). The derivation reads the declared field types, so the "raw-field mask" distinction (`floatOutsideRawField`, `Infer/Pretty.hs:195`) disappears: a `List F64` field is just `List` of `F64.str`.
- **The refusals at a known type go too**, which is a language change and a decision (Q4): `print (1, 1.5)` and `(1, 1.5) == (1, 1.5)` become valid. The cases `print-float-structure`, `print-float-record` and `eq-float-structure` are `.refused` today, and semantics §5 says "Printing a structure that holds a float is refused at compile time". Keeping them refused while `show (1, 1.5)` works would make `"{(1, 1.5)}"` an error and `show (1, 1.5)` legal.
- **The generated instance is typed Core, not source.** A derivation needs the type, which exists only after inference, so it cannot be generated as `STop` before checking. `Core.Typed.Instantiate.constructorFunction` already builds generated Core functions with `Generated` origin; a derivation builds the same way, named by `Monomorphize.typeKey` (the injective, record-order-independent type spelling), so each type has one instance.
- **Rejected: a run-time type descriptor passed to the existing renderer.** It would keep one runtime renderer, but it cannot call a user `toString` for a nested component and keeps the interpretive cost. The generated-function route does both.

## 6. `str` and `print` passed as values

A bare `str` is a reference to a binding with the requirement `toString a`, instantiated at the reference. After this design, `List.map str [1.5, 2.25]` instantiates `a := F64`, the evidence is `F64.str`, and the reference is rewritten to a reference to that global: `SVar "str"` becomes `SVar "F64.str"`, the `OpGlobal g -> SVar (checked g)` case already in `Elaboration.hs`. That is a plain reference, so it avoids the "generated reference wrapper" that blocked the eta-expansion in #200. For a structural type the global is a generated instance (§5), also a plain reference. `print` is the same with an effect on top.

The applied case (`str x`, `print x`) and the interpolation segment are the same requirement at an application, so `strvalue!` disappears as a separate site kind.

## 7. Sol parity, and the float-printing side finding

**Same checker, same requirement.** Sol runs the same inference engine and typed pipeline, so requirements, evidence and cloning are shared if the cloning is a portable pass (§3, fact 3). Sol's values carry run-time tags (`VInt`, `VNum`), so the raw-float crash does not exist there; what exists is a **formatting difference**.

**Side finding, reproduced on `c77365b4` (before #200):**

```
show : a -> String .
show x = "{x}".
main = print "{show (0.00001 + 0.0)} {F64.str (0.00001 + 0.0)} {show (0.1 + 0.2)} {F64.str (0.1 + 0.2)}".
```

gives `1.0e-5 1e-5 0.30000000000000004 0.3` under `fpr sol`. The generic Sol render (`sol-vm/Sol/Val.hs:559`, `renderNum`) prints Haskell's `show` of a `Double` ("the shortest Double form"), while `F64.str` is `FMath.dtoa d 15` ("runtime.c's dtoa, step for step"), the native format. Semantics §5 fixes 15 significant digits for `F64`. #200 stopped one path from reaching the difference (`sol/lib/plot.sol`'s `joinSemi` is now typed `F64`), but a Sol value that is rendered through the generic path still prints the long form.

With this design Sol's inexact numbers (typed `Int`, because "tInt IS Numeric" in `Sol/Infer.hs`) resolve to the builtin `toString` at `Int`, which in Sol is the generic render; and an `F64`-annotated value resolves to `F64.str`. The two agree only if `renderNum` uses `dtoa d 15`. That change alters Sol output (`0.30000000000000004` becomes `0.3`), and `print` output is declared stable (9 December), so it is a decision (Q7) and belongs before the freeze whether or not the rest of this page is built.

A user `toString` in Sol works by the same search, in a Sol script's own scope. Sol's `Sol.Specialize` is a different pass (callback specialisation on lifted Core, with budgets that "always fall back to original calls"); it is **not** the clone this design needs, and nothing here should reuse its fallback.

## 8. Separate compilation, module interfaces, hashes, `fpr commit`

- **The module hash does not change.** It is BLAKE3 over the printed syntax tree with each `use` replaced by the hash it resolved to ([BLAKE3 hash](2026-12-09-BLAKE3-MODULE-HASH.md)), so it is a function of source and imports, never of inferred types. The default profile is a pure function of that source. A call-site resolution therefore depends on the caller's hash and its imports' hashes, which a pin already covers. A non-default profile must be written in the file for the same reason.
- **Requirements appear in exported schemes**, so the interface string must carry them. `Compile.checkedInterface` returns `(name, canonicalTypeWith …)` pairs (`Compile.hs:1049-1062`), a type only; `fpr commit` stores them as `inferred NAME : TYPE` (`Commit.hs` `inferredSig`) and classifies a version as a patch only if the old set is a subset of the new set. Rendered with the row (`show : a -> String needs {toString : a -> String | r}`), adding a requirement changes the string, so it is a **major** version. That is correct: it narrows what callers may use. Removing one also changes the string and is classed major although it is compatible, as `fpr commit` is already conservative about equality. The row syntax in the interface is a decision (Q8).
- **A requirement the interface does not show would be a silent break:** today `sigOf` and `inferredSig` compare only arity, written signatures, types and constructor shapes, so a function that gains a requirement would pass as a patch. Phase 1 (§11) is what prevents that.
- **A library compiles once; the clones belong to the caller.** A library unit has only the generic body, which cannot render a float. Each use at a concrete type needs a clone emitted with the unit that holds the call, named by function and `typeKey` of the instance. Units are cached by their Core as well as their module hash ([position-free hash](2026-12-12-POSITION-FREE-MODULE-HASH.md)), so a unit that now contains a clone is a different cache entry by construction. **Not probed:** that `selectUnit` places such a clone with the caller's unit; today `selectSpecialized` adds every clone name to each selection (`Frontend/Desugar/Typed.hs:214`), which is wasteful here and needs checking.
- **QOS plugins and `--lib` images** with a requirement-bearing export: exported at a concrete type only (§4.6).

## 9. Diagnostics when nothing resolves, and retiring #200

A requirement is solved by the default derivation for every type the compiler knows, so "nothing resolves" is rare and specific:

| Case | Message (shape) |
|---|---|
| a type no derivation covers and no `toString` in scope | `show reaches MyAbstract here: no toString : MyAbstract -> String is in scope, and the type has no derivation` |
| a `toString` in scope with the wrong type | the candidate, its type, and the type wanted |
| a variable never fixed (`print []`) | not an error: no value of the type exists, so the generic render is never reached; a remark |
| polymorphic recursion, an exported generic, an unknown callee | the requirement and the call, and "write a concrete wrapper" (§4.6) |
| shadowed candidate | a remark naming the shadowed definition, not an error |

Every message names the function, the type and where the requirement came from, as #200's messages do.

**Retired by Phase 5:** `checkEqInstances`, `checkFloatNeeds`, `iEqNeeds`, `iStrNeeds`, `strvalue!`, `resolveStrValueSite`, the `str!`-only restriction in `planRenderer`, the float-holding refusals in `resolveStrSite` and `resolveEqSite` (if Q4 is yes), and the paths-in-`iDefTypes` machinery. `iEqInstances` stays: `checkMailboxTypes` uses it for actor handles.

## 10. Tests

The #200 conformance cases turn from refusals into run-and-print cases. Expected outputs follow the rules above and `print-str-value-ok.expected` (`[1.5, 2.25]`); each is to be **confirmed against a build when its phase lands**:

| Case today | Becomes | Expected |
|---|---|---|
| `print-float-polymorphic.refused` | `.expected` | `(1, 1.5)` |
| `print-float-polymorphic-bare.refused` | `.expected` | `1.5` |
| `print-str-value.refused` | `.expected` | `[1.5, 2.25]` |
| `eq-float-polymorphic.refused` | `.expected` | `True` |
| `print-float-structure`, `print-float-record`, `eq-float-structure` (if Q4 is yes) | `.expected` | the semantics §5 forms |

New cases:

- the two **local-function** programs of §2 (refused in Phase 0, run in Phase 3);
- a user `toString` at a user type, used directly, through `show`, inside a list, a tuple and a record, and shadowed by a local one;
- a `toString` defined after the call in source order (the order rule), and in an importing module vs the library;
- `nan == nan` and `-0.0 == 0.0` through a polymorphic `==` helper and inside a tuple;
- polymorphic recursion with a render: refused with the §9 message;
- **a differential, not a hand-written list:** for each type the existing `print-*` cases cover, the derived render's bytes equal the old runtime render's bytes (negative arguments parenthesised, strings unquoted inside structures, `F32` width), run natively and under Sol. This is the check that "the output of every program that compiled does not change".
- the whole conformance set natively and under Sol, with the 13 known Sol failures not growing, and `fpr check` over the 840 tracked `.fpr` files unchanged except for the cases that stop being refused (the differential used for #200).

Compile-time cost is a real risk, as every clone is compile work: measure `compile-budget` on the examples and `std` before and after Phase 3. **No performance number is claimed here.** "Zero overhead" is a success criterion to be measured (a render in a hot loop, direct call vs today's generic render), not an assumption.

## 11. Phased plan

| Phase | What | Exit test | Size |
|---|---|---|---|
| **0, before the freeze, independent** | (a) refuse the local polymorphic render and `==` (extend `checkFloatNeeds` to local bindings); (b) decide Sol `renderNum` (Q7); (c) reserve `toString` (Q9) | the two §2 local programs are refused; Sol and native agree on `show (0.1 + 0.2)` | small |
| **1** | the requirement row on the scheme (§4.3), inferred for every binding; shown in `fpr check` output and in the `fpr commit` interface; behaviour unchanged (still refuses floats) | every existing program unchanged; `fpr commit` classes an added requirement as major | medium: `Scheme` is matched in 46 files |
| **2** | the resolution profile and default search (§4.4, §4.5) for **known** types: a user `toString` is used at a concrete type; source order and the home-namespace step | the user-`toString` cases; the shadowing and order cases | medium |
| **3** | evidence at calls, forwarding, and the mandatory clone in the portable `Specialize` path (§4.6); the refusals of §9; `planExpr` accepts a global renderer | `show` at `Int`, `String`, `F64` and a user type works natively and in Sol; local functions work; polymorphic recursion refused | large |
| **4** | the derivation for tuples, lists, records and constructors, typed Core, named by `typeKey`; `==` the same (§5) | the differential of §10; `print (1, 1.5)` and `(1, 1.5) == (1, 1.5)` per Q4 | large |
| **5** | `str`/`print` as values; Sol parity; retire the #200 machinery (§9); the #200 cases become run-and-print | §10 in full, with `compile-budget` and the hot-loop measurement | medium |

Phases 0 to 2 can each land alone and change nothing a correct program prints. The risky transition is Phase 3 to 4: from Phase 3 until Phase 4, a requirement at a structural type still falls to the old rule (refuse a float, generic render otherwise).

## 12. Where it fits relative to the freeze

[Release criteria §1](2026-12-03-V1-RELEASE-CRITERIA.md) freezes the meaning of programs that compile. #200's refusal is a restriction, and relaxing a refusal later accepts more programs without changing any accepted one, so **the fix itself can be 1.x**. Three things cannot wait, because each changes what an accepted program means or what 1.0 promises:

1. **The name `toString`.** Once it is searched, a program that defines a function of that name would start being used by interpolation. No `.fpr` or `.sol` file in the tree defines one today (`git grep` finds only JavaScript `toString` calls inside string literals in `std/signkey.fpr` and `std/mediajs.fpr`), but a user's program may. After the freeze that is a breaking change, so reserve it before (Q9). **`eq` is not safe as the equality name** and the design does not use it: the tree defines `eq` four times already (`std/mediajs.fpr:47`, `examples/printer-dashboard/videoplayer.fpr:29` and `careprogram.fpr:13`, `sol/web/client.fpr:17`; the last three build JavaScript ASTs and would not match by type) plus `tests/baremetal/raw_i32.fpr:34`, `eq : I64 -> I64 -> Bool`, which would match, and the conformance case `eq-float-polymorphic` defines a generic `eq : a -> a -> Bool` as `x == y`, which a search for `eq` would find for `==` inside itself.
2. **Sol's float format** (Q7), because `print` output is stable from 9 December.
3. **Q2.** [Core spec Q2](2026-11-19-V1-CORE-SPEC.md) decided "no implicit typeclass resolution in v1.0. Implicit `Eq`/`Ord`/`Show` may be added compatibly later." This design is a search by name and type, with no class, but it **is** implicit resolution, and "compatibly" is only true if the names are reserved first (item 1). If the design lands in 1.x, Q2's text needs an amendment recording that this is the "later" it allowed.

**Recommendation:** Phase 0 and the name reservation in 1.0; Phases 1 to 5 in 1.x. If Jack wants the full fix in 1.0 instead, Phases 1 to 5 are the critical path of the release, and the interface format (Q8) must be fixed first, since `fpr commit` versions record it.

## 13. Open questions and decisions for Jack

| # | Question | Recommendation | |
|---|---|---|---|
| Q1 | **Scope:** call site (the scope at the call that fixes the type) or definition site? | **Call site** (§4.5): a definition-site rule cannot find a toString for a type defined later or in the application. Accept the coherence cost. | **blocks** Phase 2 |
| Q2 | **Tie-break:** most recently defined wins silently (your default), or several candidates in one scope an error, as for operators (`namedOpTargets`)? | Silent, most recent wins, as you said, with a remark naming the shadowed one. | |
| Q3 | **Imported types:** after the lexical scope, also search `<TypeHome>.toString` for a nominal type? | Yes, as the last step before the built-in derivation, as operators already do. | **blocks** Phase 2 |
| Q4 | **Lift the known-type float refusals** (`print (1, 1.5)`, `(1, 1.5) == (1, 1.5)`) in the same change? | Yes: otherwise `"{(1, 1.5)}"` stays an error while `show (1, 1.5)` works. Amends semantics §5 "Limits". | **blocks** Phase 4 |
| Q5 | **Spelling of the equality requirement.** Is it a function named `eq`, or the `(==)` member of the existing `Eq` sig? Does `==` at a user type then use a user-written one? | The `(==)` member (`Eq = Sig { (==) : t -> t -> Bool }`, found as `<Struct>.==`): no new name, and `eq` collides with code already in the tree (§12). `==` stays structural but calls a user `<Struct>.==` for a type that has one, and for components of a structure. | |
| Q6 | **A variable never fixed** (`print []`): error, or the generic render? | The generic render with a remark: no value of that type exists, so it is never reached. | |
| Q7 | **Sol's generic float render:** change `renderNum` to `dtoa d 15` so `show (0.1 + 0.2)` is `0.3` in Sol as natively? It changes Sol output. | Yes, before the freeze (semantics §5 fixes 15 digits; Q6 parity). Check `sol/lib` and the web examples for code that relies on the long form (not done). | **blocks** Phase 0(b) |
| Q8 | **How the requirement is written** in an interface and an error: `needs {toString : a -> String | r}`, or another form? Is it ever written in a signature? | Show it exactly as inferred, as above; never required in a written signature; a written signature must be no more general than the inferred one. | **blocks** Phase 1 |
| Q9 | **Reserve `toString` now** (a warning on a definition of that name whose type matches `T -> String`), or pick a different name? | Warn now, in 1.0, and keep the name you chose. **Built 25 Dec as recommended** (`reserveToString` in `compiler/Infer.hs`). It was not a recorded decision: if another name is chosen, the warning moves with one string. | **blocks** the freeze |
| Q10 | **1.0 or 1.x?** | Phase 0 and Q9 in 1.0; the rest in 1.x (§12). Amend Q2's text when it lands. | **blocks** planning |
| Q11 | **A non-default profile** in 1.0? | No: ship the default only, and reserve the word. | |

## 14. Method

- Read: `compiler/Infer.hs`, `Infer/Operators.hs`, `Infer/State.hs`, `Infer/Elaboration.hs`, `Frontend/Desugar/Typed.hs`, `Core/Typed/Specialize.hs`, `Core/Typed/Monomorphize.hs`, `Struct.hs`, `Compile.hs`, `Compiler/Native/Core.hs`, `Commit.hs`, `Compiler/VectorLayout.hs`, `sol-vm/Sol/Infer.hs`, `sol-vm/Sol/Val.hs`, `Sol/TypedLower.hs` and the pages linked above.
- Run: `fpr check` on the five #200 conformance cases (messages quoted in §2 are its output); `fpr run` and `fpr build` on the two local-function programs (exit 139, on `73e24009`); `fpr sol` on the float-format program (on `c77365b4`).
- **Not probed:** the hot-loop cost of any of this (nothing is built); that `selectUnit` places a clone with its caller (§8); that a leading-`_` generated name is allowed (N4 of the [audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md) says it does not parse today, so generated instance names must avoid it); macOS arm64 and Linux arm64; QOS at its pin.
