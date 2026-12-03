# Effect and coeffect declarations in the `Name = Former` style (amendment)

4 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md) §5.1 and §8.
Owner's direction: declarations should match the existing right-hand-side
syntax for types. Nothing here changes code.

## 1. The change

FP-RISC declares a named thing as `Name = Former …`, with `:` reserved for
signatures:

```
Card    = Type (Card Int String Int).
Arith   = Sig { add : t -> t -> t, zero : t }.
IntNum  = Struct Arith { add = fn a b -> a + b, zero = 0 }.
Regs    = Layout { ctrl : U32, data : U32 @ 4 }.
```

Today effects and coeffects are the exceptions: they start with a lowercase
keyword. Proposed:

| Today | Proposed |
|---|---|
| `effect Process { run : ProcessSpec String -> Result ProcessResult String }.` | `Process = Effect { run : ProcessSpec String -> Result ProcessResult String }.` |
| `coeffect BuildEnv : BoardConfig.` | `BuildEnv = Coeffect BoardConfig.` |
| `capability coeffect Board : Cap.Serial.` ([capabilities amendment](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md)) | `Board = Coeffect Cap.Serial.` |

`=`, not `:`. `Board : Coeffect T.` would read as a type signature for a value
named `Board`, which is what `:` means everywhere else. `=` says the name is
defined as an effect or a coeffect, exactly as `Type` and `Sig` do.

## 2. Why

**Consistency.** Two of the language's declaration forms stop being
special. A reader who knows `Name = Sig { … }` can read
`Name = Effect { … }`.

**An effect has the shape of a `Sig`.** Both are a name plus typed fields.
That is also what an effect compiles to: `lowerEffects` turns an effect into
a record of handler functions, passed as a hidden argument
(`compiler/Effects.hs`, Milestone 3 item 7). A record that implements a
`Sig` is a `Struct`. §5 notes where that could lead.

**Fewer reserved words.** `effect` and `coeffect` no longer start a
declaration, so they need not be reserved there. `Effect` and `Coeffect`
mean something only right after `Name =`, as `Type`, `Struct`, `Sig` and
`Layout` already do. The clash is real today: `tests/std/game.fpr` defines a
function called `effect` (`effect Game.EQuit = "quit".`), and
`std/browser.fpr` uses `effect` as a parameter name. The
[profile gate](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md) currently
handles this by making the words contextual when the feature is off. With
this change the declaration words drop out of that list altogether.

**No separate capability keyword.** The capabilities amendment drafted
`capability coeffect`. Capability types (`Cap.Serial`, `Cap.Net`,
`Cap.Proc`, `Cap.Fs`) are abstract and made only by `std/cap`, so whether a
coeffect is a capability follows from its type: `Board = Coeffect Cap.Serial.`
gets the never-inferred and no-escape rules because `Cap.Serial` is a
capability type. One way to say it instead of two.

## 3. What does not change

- **Expressions:** `perform`, `handle … in`, `forward`, `exit`, `get`,
  `with` and `with managed` are expressions, not declarations, and stay as
  they are.
- **Contract clauses:** `| coeffect BuildEnv | effect Ops.Process` in a
  signature stay lowercase. They qualify a signature, like `| pure` and
  `| trusted pure`, rather than declare anything.
- **Qualified use:** `Ops.Process.run`, `Ops.Workspace` and module-qualified
  identity (§5.1 of the proposal) are unchanged.
- **Lowering and checking:** the parser produces the same `TEffect` and
  `TCoeffect` nodes, so nothing after parsing changes.

## 4. Grammar and migration

Two productions beside the existing ones in
`compiler/Frontend/Parser.hs`:

- `Name = Effect { op : T, … }.` reuses `sigDecl`'s field parser and
  produces `TEffect n ops`. Unlike `Sig`, every field must have a type.
- `Name = Coeffect T.` follows `typeDecl`'s single-type (newtype) case and
  produces `TCoeffect n t`.

Both commit after reading `Name = Effect` / `Name = Coeffect`, as
`layoutDecl` does after `Name = Layout`, so an error inside the braces says
what was expected.

Existing declarations: 9 `effect` and 10 `coeffect` declarations in 12
`.sol` files (`sol/lib/ops.sol` holds six effects and one coeffect), plus
about 90 inline test sources in `tests/EffectsCheck.hs`.

| Phase | Old form | New form |
|---|---|---|
| S0 | accepted | accepted; a one-shot rewrite tool converts old to new |
| S1 | accepted with a deprecation warning, via the same `$deprecated` mechanism `std` uses | the documented form |
| S2 (before 1.0-rel) | refused, with the rewrite printed | the only form |

The rewrite is mechanical: `effect N {` becomes `N = Effect {`, and
`coeffect N : T.` becomes `N = Coeffect T.` The repository's files and the
test sources can move in the same change that adds S0. S2 must land before
the 1.0-rel freeze, because removing the old form afterwards would break
programs that opted in.

## 5. A follow-up this enables (not proposed here)

Because an effect is a `Sig` in shape, a reusable handler could be an
ordinary `Struct`:

```
LiveProc  = Struct Ops.Process { run = Ops.liveProcess }.
DryProc   = Struct Ops.Process { run = Ops.mockProcessFrom table }.

handle LiveProc in { build Unit }
```

That gives a name to the handler a library wants to share. The
[script ports](2026-12-03-EFFECTS-SCRIPT-PORTS.md) §2.1 found that gap; it
was solved with handling functions (`onHost`), which work today. Whether a
`Struct` handler is worth a second spelling is a separate question. It is
recorded here only because the syntax change makes it natural.

## 6. Changes to the proposal

- **§5.1:** `coeffect BuildConfig : Config.` becomes
  `BuildConfig = Coeffect Config.` in the text and every example.
- **§8:** `effect Process { … }.` becomes `Process = Effect { … }.` in the
  text and every example; likewise every later example in §9–§18.
- **Profile gating §2:** `effect` and `coeffect` leave the list of words
  that are gated as declaration keywords; `Effect` and `Coeffect` are
  contextual after `Name =`.
- **Capabilities amendment §3:** `capability coeffect` is replaced by "a
  coeffect whose type is a capability type" (updated in that PR).

## 7. Open points for the owner

1. **Contract clauses.** Keep `| coeffect X | effect Y` lowercase
   (recommended), or capitalise them to `| Coeffect X | Effect Y` for
   symmetry with the declarations?
2. **Explicit capability marker.** Rely on the type (recommended), or
   spell capabilities `Board = Capability Cap.Serial.` so the declaration
   alone shows it?
3. **Pace.** Ship S0 and S1 together and S2 at 0.19, or move straight to S2
   since there are only 19 declarations?

## 8. Built: phase S0 (4 December)

`Name = Effect { op : T, ... }.` and `Name = Coeffect T.` parse
(`effectFormer` and `coeffectFormer` in
[compiler/Frontend/Parser.hs](../compiler/Frontend/Parser.hs)) and produce
the same `TEffect` and `TCoeffect` declarations as the keyword forms, so a
file's hash does not depend on which form it uses. Both are behind the
`effects` feature, like the keyword forms. The keyword forms are still
accepted, with no warning (S0).

The 9 `effect` and 10 `coeffect` declarations in the tree's 12 `.sol` files
and the 90 in groups 1-44 of `tests/EffectsCheck.hs` use the new form. Group
45 keeps keyword-form sources and checks the two forms give the same
declarations.

The open points in §7 were taken as recommended: contract clauses stay
lowercase, a capability is recognised by its type, and S1 and S2 are not
done. No rewrite tool was written: the tree was converted with a regular
expression, and nothing outside it is known to use the feature.

One difference from §4: an error inside `Name = Effect { ... }` is reported
where the parser got furthest across the alternatives, which is not always
the field.
