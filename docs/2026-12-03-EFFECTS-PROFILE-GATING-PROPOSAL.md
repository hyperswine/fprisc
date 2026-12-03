# Gating named effects behind a profile

Kind: **proposal**. Written 3 December 2026. Nothing here changes code.

The named effects and coeffects system landed on 2–3 December
([the 2 December proposal](2026-12-02-EFFECTS-PROPOSAL.md)). The
[implementation review](2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md)
found holes, and that the pass ran on every program: at `d8330587`,
`hello` compile allocation was +10.4% against the 10% budget margin.
Later the same day many of those holes were fixed, Q3 option A landed
(`| trusted pure`, `parMap` takes `(a -> b | pure)`, raw I/O is the
built-in effect `IO`; see
[the Q3 page](2026-12-03-Q3-PURITY-AND-EFFECTS.md) §7), and compile
baselines were re-recorded at `46c08cbf` after `hello` had reached
+10.8% over the 10% margin (exact-Int, the effects milestones, and
patterns slice 1, accepted as the cost of those features;
`d14a685b`). The named surface is still always on: its keywords are
reserved, and the pass still runs.

This page proposes to gate the *named* effects and coeffects surface
behind an opt-in feature on the existing profile line, so a module or
a project may write `profile base, effects.`

## 1. Syntax and placement

A file already declares its language profile in the first lines
([PROFILES](2026-09-19-PROFILES.md)):

```text
profile base.
profile sol.
unsafe base.
```

The language profiles are `builtin`, `base`, `extbase` and `sol`
(`profileNames` in
[compiler/Frontend/Normalize.hs](../compiler/Frontend/Normalize.hs)).
A `.sol` file is `sol` without saying so. A file that says nothing is
`base`. `--profile=` serves a file that says nothing and may not
contradict one that does.

**Proposal.** The same line may list one language profile and then
feature names, comma-separated:

```text
profile base, effects.
profile sol, effects.
unsafe base, effects.
```

`base` (or `builtin` / `extbase` / `sol`) still means what it means
today: the surface and the systems. `effects` is a feature add-on, not
a fifth language profile. The language profile is exactly one of the
four names, and it comes first. `profile effects.` is refused: name
the language profile. A `.sol` file that wants the feature writes
`profile sol, effects.`

Default when the line is omitted: the language profile is unchanged
(`base`, or `sol` for `.sol` files); the `effects` feature is off.

**Project manifest.** `fpr.toml` has no profile field today; unknown
keys are an error ([sol-vm/Project.hs](../sol-vm/Project.hs), format
1). Add an optional quoted string under `[project]`:

```toml
[project]
name = "archive-tools"
kind = "sol"
entry = "src/main.sol"
profile = "sol, effects"
```

This is the default for files in this project that do not declare a
profile line. A file that writes `profile sol.` (no `effects`) stays
off, even if the manifest is on; a file that writes
`profile sol, effects.` is on, even if the manifest does not mention
it. The file wins. `--profile=` is extended to accept the same
comma-separated string, with the same "serves a file that says
nothing / may not contradict" rule.

Packages (`fpr pkg`) do not gain a new index field. Each source file
in a package declares its own line, the way they already declare
`profile base.`

`unsafe base, effects.` is the blanket-unsafe marker and the combined
profile in one line, matching `unsafe base.` today.

Representation stays on the reserved `$profile` `TSig`: the language
name is the `TCon` and the feature names are its arguments,
`TCon "base" [TCon "effects" []]`. `declaredProfile` still returns the
language name. A new `declaredFeatures` returns the add-ons. An
unknown feature name is refused at the profile line, with the known
list.

## 2. What is gated, and what is not

**Not gated** — already default language (Q3 option A, 3 December):

- `| pure` and `| trusted pure`
- callback parameters `(a -> b | pure)`
- the built-in effect `IO` in a declared contract

These stay available in every language profile. `parMap` in
[std/list.fpr](../std/list.fpr) and [std/vector.fpr](../std/vector.fpr)
depends on them. The contract-level checker still runs when a program
uses these clauses (including by importing `std/list`).

**Gated** — requires `effects`:

- `coeffect C : T.` and `effect E { op : A -> B }.` declarations
- `| coeffect` and `| effect E` clauses, including effect and
  coeffect variables on callbacks (`(a -> b | coeffect c | effect e)`)
- expressions: `get`, `with` / `with managed`, `perform`,
  `handle … in`, `forward`, `exit`, `stage`
- `managed` as the `with managed` keyword

When the feature is off:

- Those words are ordinary identifiers, contextual the way `as`
  already is (patterns slice 1). `get Key` is a function application
  again; a user function named `get` is fine.
  [std/browser.fpr](../std/browser.fpr) already uses `effect` as a
  parameter name.
- The named-effects part of the pass is not run. If the program also
  has no `| pure` / `| trusted pure` / `IO` contracts (`hello`, and
  typical Base programs that do not import `parMap`), the whole
  effects pass is skipped. That is the compile-budget short-circuit
  the review asked for.
- If a file uses gated syntax without the feature, it is a profile
  error, not a parse error, and the message says how to opt in:
  "effect syntax needs the effects feature (declare `profile base, effects.`)."

`stage` as used for Sol journals and `--resume` is part of the named
surface and stays behind the gate. Programs that want it opt in.

## 3. Cross-module rules

The feature is per source file (plus the project default above).

- A file without `effects` may `use` a module that has it.
- Using a name whose contract mentions a *named* effect or coeffect
  (anything other than `pure`, `trusted pure`, or `IO`) is refused
  unless this file also has `effects`. The message names the callee
  and the missing feature. Mention is use, as today.
- Pure names, and names whose only effect is `IO`, from an effects
  module may be used without opting in.

[std/effect.fpr](../std/effect.fpr) declares `profile base, effects.`
[sol/lib/ops.sol](../sol/lib/ops.sol) declares `profile sol, effects.`
A script that uses `std/effect` or `sol/lib/ops` and calls
`Effect.traverse` or an `Ops` operation must opt in; a script that
never mentions those names does not.

The prelude stays free of named-effect declarations.

**Builtin.** Review bug 10 is already fixed: the builtin profile no
longer skips effect errors. `profile builtin, effects.` is valid and
is checked. `profile builtin.` without the feature behaves like the
others: no named-effect syntax, keywords are names, the named-effects
pass is skipped.

## 4. Status

Experimental, and outside the 1.0 compatibility promise. The gate
itself (`profile base, effects.` and the `fpr.toml` `profile` field)
is ordinary 0.18 surface and would freeze with everything else at
1.0-rel; the meaning of a program that does *not* opt in must not
change in 1.x. The named effects surface behind the gate may still
change or be removed.

Path at 0.19 / 1.0-rel:

- Keep it gated through 0.18 and decide then, with the dogfood data,
  whether to promote it to default, keep it opt-in, or drop it.
- Promoting it would re-reserve the keywords and re-introduce the
  pass on every program; that is a breaking change and must happen
  before the freeze, not after.
- The type-level effect bit (Q3 option B) stays deferred to 2.0, as
  decided. This gate does not replace that work and does not block it.
- The [scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md)
  (infer undeclared contracts, effect-polymorphic `std/list`) is a
  separate, still-undecided proposal. If it lands, those list
  signatures would need the `effects` feature at their use sites, or
  they would stay in `std/effect`.

## 5. Data-gathering

Nothing downstream used `get` or named effects at review time (no
uses in fprisc, terra-ii, newstorygame, qos, or printer). Gather data
in 0.18 by opting in at two or three real sites, not by leaving the
feature default.

1. **A Sol tool with `stage` / `--resume`.** Port
   [tools/linux-archive.sol](../tools/linux-archive.sol) and/or
   [machine/tangnano20k/board-host.sol](../machine/tangnano20k/board-host.sol)
   through [sol/lib/ops.sol](../sol/lib/ops.sol) (the same pair the
   scripts amendment already names).
   [sol/examples/ops_pipeline.sol](../sol/examples/ops_pipeline.sol)
   is the small fixture, not the proof.
2. **A service with a config coeffect.** Pick a program that already
   threads a config record through many calls — a printer-dashboard
   service under [examples/printer-dashboard/](../examples/printer-dashboard/)
   or a QOS app — and write it as `coeffect Cfg`.
3. Optional third: keep `sol/lib/ops.sol` itself as the library under
   test, once it declares the profile.

Record, for each site:

- whether the profile line was annoying, and how often a callee had
  to opt in because a contract went viral
- keyword clashes the gate avoided, or that still surprised
- remaining holes actually hit (aliases and stored functions, `exit`
  not lowered per site, a value stored outside `with managed`, linear
  coeffects)
- whether `IO` plus named effects felt like one system
- compile allocation and time of that program with the pass on,
  against the same program before the port (measured, not estimated)

## 6. Future feature names

The comma list is the extension point only. A later experimental
surface can be another name beside `effects`, independently opt-in,
still next to one language profile. This page does not propose any
other name.

## 7. Implementation sketch

Docs only for this PR. A later change, if this proposal is accepted:

- [compiler/Frontend/Parser.hs](../compiler/Frontend/Parser.hs):
  `profileDecl` / `unsafeModuleDecl` accept a comma-separated feature
  list after the language name. Prefer contextual productions for the
  gated words, matching `as`, so they remain identifiers when the
  feature is off; reject a gated form with the profile diagnostic
  after `declaredFeatures` is known. The profile line is still in the
  first lines, so a pre-scan is available if the grammar needs it.
- [compiler/Frontend/Normalize.hs](../compiler/Frontend/Normalize.hs):
  `declaredFeatures`.
- [compiler/Compile.hs](../compiler/Compile.hs) and
  [sol-vm/Build.hs](../sol-vm/Build.hs): compute the effective profile
  (file, else manifest, else `--profile=`, else the default). Skip
  `checkEffectsTrusting` / `lowerCoeffects` when the feature is off
  and the program has no `| pure` / `| trusted pure` / `IO`
  contracts.
- [sol-vm/Project.hs](../sol-vm/Project.hs): optional
  `[project] profile` in format 1 (add it to the known keys; do not
  bump the format number for one optional string).
- Headers on [std/effect.fpr](../std/effect.fpr) and
  [sol/lib/ops.sol](../sol/lib/ops.sol).
- Diagnostics: one profile error, with a span on the first gated
  construct.
- Tests: profile parsing and contradiction; keywords as identifiers
  with the feature off; gated syntax without the feature; cross-module
  use of a named-effect contract; `std/effect` and `ops.sol` still
  pass `EffectsCheck` with the declaration; a hello-shaped program
  does not enter the pass.
- CI: skipping the pass on programs that never used effects may move
  the compile-budget figures (`hello` was the one that broke the old
  10% margin). Re-record baselines only if they move, in that
  implementation PR, not here. No new long CI job.

Size: small. Parser, a feature bit, the skip, contextual keywords,
the manifest field, a few headers, and tests. Comparable to making
`as` contextual plus the short-circuit the review already wanted.

## 8. Open questions

1. Should a file without `effects` be allowed to use *pure* names
   from an effects module (the recommendation here), or must any
   `use` of such a module opt in?
2. Is `profile = "sol, effects"` in `fpr.toml` the right spelling, or
   a list `features = ["effects"]` beside an unchanged language
   profile?
3. Should `profile effects.` be accepted as shorthand for
   `profile base, effects.` (and, for `.sol`, `profile sol, effects.`)?
4. When an opted-in module is compiled as `--lib`, do importers see
   its feature bit in the module hash / interface, or only by reading
   its source?
5. At 1.0-rel, is the gate itself frozen (this page's recommendation)
   even if the named surface behind it stays experimental?
