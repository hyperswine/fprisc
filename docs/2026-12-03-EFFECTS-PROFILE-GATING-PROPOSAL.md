# Gating named effects behind a profile

Kind: **proposal**. Written 3 December 2026. Decisions in §8 taken
the same day. Nothing here changes code.

**Amended 8 December 2026** ([v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
§1.2): the gate itself, and `| pure` / `| trusted pure` / `IO`, freeze at
1.0-rel, as §8.5 already promised for the gate. The named effects surface
stays experimental. **§10 ("Sol has effects by default", 4 December) is
reversed for 1.0:** Sol opts in with `profile sol, effects.` (or the
equivalent) like other profiles. That default change is breaking for
scripts that use the named surface and is not built yet.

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
list. After 1.0-rel, a retired name such as `effects` stays on that
list and becomes a no-op with a warning (§8), not an unknown-feature
error.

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

The feature is per source file (plus the project default above). The
check is at the import boundary, against the imported module's
compiled interface, so a `--lib` importer is checked without that
module's source (§8).

- A file without `effects` may `use` a module that has it, and may
  use that module's pure names and names whose only effect is `IO`.
- Using a name whose type or contract needs a *named* effect or
  coeffect (anything other than `pure`, `trusted pure`, or `IO`) is
  refused unless this file also has `effects`. That includes a name
  that returns a closure which performs named effects. The message
  names the callee and the missing feature. Mention is use, as today.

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
is ordinary 0.18 surface and freezes with everything else at 1.0-rel,
even if the named surface behind it stays experimental (§8). The
meaning of a program that does *not* opt in must not change in 1.x.
The named effects surface behind the gate may still change or be
removed; if it is removed, the header keeps parsing and is a no-op
with a warning, not an unknown-feature error.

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
other name. A separate `features = [...]` list in `fpr.toml` is not
introduced for this one gate; revisit it only if more gates appear
(§8).

## 7. Implementation sketch

Docs only for this PR. A later change, now that §8 is decided:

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
  bump the format number for one optional string). The spelling is
  the same comma-separated string as the source line, not a separate
  `features` list.
- Record the feature bit in the compiled module interface (and in the
  module hash), so a `--lib` importer is checked without the
  library's source.
- Headers on [std/effect.fpr](../std/effect.fpr) and
  [sol/lib/ops.sol](../sol/lib/ops.sol).
- Diagnostics: one profile error, with a span on the first gated
  construct. `profile effects.` is refused (a language profile is
  required).
- Tests: profile parsing and contradiction; `profile effects.`
  refused; keywords as identifiers with the feature off; gated syntax
  without the feature; cross-module use of a named-effect contract,
  including a name that returns a closure which performs named
  effects; a `--lib` import checked from the interface alone;
  `std/effect` and `ops.sol` still pass `EffectsCheck` with the
  declaration; a hello-shaped program does not enter the pass.
- CI: skipping the pass on programs that never used effects may move
  the compile-budget figures (`hello` was the one that broke the old
  10% margin). Re-record baselines only if they move, in that
  implementation PR, not here. No new long CI job.

Size: small. Parser, a feature bit, the skip, contextual keywords,
the manifest field, the interface bit, a few headers, and tests.
Comparable to making `as` contextual plus the short-circuit the
review already wanted.

## 8. Decisions

Decided 3 December 2026: the recommendations on the open questions,
as asked.

1. **Pure and `IO`-only names.** A file without the feature may use
   pure or `IO`-only names from an effects module. The check is at
   the import boundary: a name whose type or contract needs named
   effects — including one that returns a closure that performs them
   — requires the importer to opt in. Mention is use, as today.

   Alternative considered: any `use` of an effects module would force
   the importer to opt in. That is simpler, but it would reserve the
   keywords and run the named-effects pass in a file that only called
   a pure helper, which is the opposite of the gate.

2. **Manifest spelling.** `fpr.toml` uses the single
   `profile = "sol, effects"` string, matching the in-file line. A
   separate `features = ["effects"]` list is not added; revisit it
   only if more gates appear.

   Alternative considered: a `features` array beside an unchanged
   language profile. That splits one fact across two keys and
   disagrees with the source line for no present gain.

3. **No shorthand.** `profile effects.` is refused. A language
   profile is always required (`profile base, effects.`, or
   `profile sol, effects.` in a `.sol` file).

   Alternative considered: treat `profile effects.` as
   `profile base, effects.` (and as `sol` in a `.sol` file). That
   hides which language profile is in force and makes a later second
   feature harder to read.

4. **Compiled interface.** The feature bit is recorded in the
   compiled module interface, so a `--lib` importer is checked
   without the library's source. Importers still follow the rule in
   (1).

   Alternative considered: read the feature only from source. That
   would fail for a `--lib` unit whose source is not on the search
   path, or would force every such library to ship source just for
   the check.

5. **The gate freezes at 1.0-rel** even if the named surface behind
   it stays experimental. The meaning of a program that does not opt
   in must not change in 1.x. If named effects are later removed,
   `profile base, effects.` (and the `fpr.toml` field) keeps parsing:
   it is a no-op with a warning, not an unknown-feature error.

   Alternative considered: leave the gate unfrozen so the line could
   be withdrawn after 1.0. That would break programs that opted in,
   even if the named surface itself had already gone.

## 9. Built (3 December, night)

The gate is implemented as decided in §8. This section records what was
built and where it differs from the sketch in §7.

(§10 changes one thing after this was written: the `sol` profile has the
feature without listing it. Read the Sol parts of this section with §10.)

**The line.** `profile LANG, effects.` and `unsafe LANG, effects.` parse;
`profile effects.` is refused ("a feature, not a language profile") and an
unknown feature is refused with the known list. `featureNames`,
`declaredFeatures` and `declaredProfileLine` are in
[compiler/Frontend/Normalize.hs](../compiler/Frontend/Normalize.hs).

**The grammar.** The parser carries one flag
([compiler/Frontend/Lexer.hs](../compiler/Frontend/Lexer.hs), `Gate`), set by
the profile line. With the flag off:

- `get`, `perform`, `forward` and `exit` are ordinary identifiers. Their
  productions do not apply.
- `with ... as ... in`, `handle ... in`, `stage "label" { }`, `coeffect` and
  `effect` declarations, `| coeffect`, `| effect Name` and callback clauses
  still parse, and each reports at its own position:
  "`with` is effect syntax, which needs the effects feature (declare
  `profile base, effects.`; Sol scripts have it)".
  `stage` alone, `effect` and `coeffect` are usable as names.
- `| pure`, `| trusted pure`, `(a -> b | pure)` and `| effect IO` are not
  gated.

`program` keeps its type; `programWith defaults` is the same grammar with a
project default applied.

**The project default.** `[project] profile = "base, effects"` in `fpr.toml`
(format 1, optional; [sol-vm/Project.hs](../sol-vm/Project.hs) validates it).
[compiler/Frontend/ProjectProfile.hs](../compiler/Frontend/ProjectProfile.hs)
finds the nearest manifest above a source file. It applies to files with no
profile line, in native builds and in Sol. It does not apply under `.fpr/`
(fetched packages and the store), to `sol -e`, or to the REPL: text given
there writes the line itself. A file that relied on the default has that
recorded in its parsed form; a file with no effect syntax parses the same in
any project, so its hash does not depend on where it sits.

`fpr commit` refuses a module that relies on the project default, because a
committed blob is read from the store, outside the project. The fix is the
line in the file.

**The flag.** `--profile=base,effects` (and `sol,effects`) serves a root file
that has no line and no project default. If the file has a line that leaves
the feature out, the compile is refused. The plain `--profile=base` spellings
are unchanged.

**The skip.** When a program has no effect declarations, no contract clauses
and no file with the feature, the effect diagnostics and the lowering are not
run ([compiler/Compile.hs](../compiler/Compile.hs), and the same in
[sol-vm/Sol/Main.hs](../sol-vm/Sol/Main.hs)). The hello program's assembly is
byte-identical with the pass skipped.

**The import boundary (§3).** A file without the feature may use a module
that has it. Using a name whose declared or inferred contract has a named
effect or coeffect, or a function that takes a handled callback, is an
effect error naming the function, the name and the requirement:
"'helper' uses 'L.note', which needs effect L.Log: this file needs the
effects feature". Names that are pure, `IO`-only, or that handle their own
effects pass. `EffectEnv` gained `envPlain` for this.

**The compiled interface (§8, decision 4).** There is no import path in the
compiler today that checks an importer without parsing the imported unit:
`use` loads source, including pinned versions from the store and `--lib`
units. So the bit is the unit's profile line. It is part of the parsed unit,
of the module hash, and of the signature `fpr commit` compares (adding or
removing the feature is a signature change). If a source-less interface is
added later, it must carry the same line.

**Files that gained the line.** One: `std/effect.fpr`. The Sol scripts that
use effects need none (§10). No other file in the tree needed a change.

**Tests.** Group 45 of [tests/EffectsCheck.hs](../tests/EffectsCheck.hs):
the line and its refusals; the effect words as names with the feature off;
each gated form naming itself; the ungated clauses; the default, the
file-wins rule and the recorded default; the manifest and the flag through
`fpr compile`; the import boundary natively and in Sol; `std/effect.fpr` and
`sol/lib/ops.sol` checking. The other 44 groups parse and write their
programs with the feature on.

**Left open.** The code examples in the effects pages of 3 December were
written before the gate and do not show the line. The REPL has no way to
turn the feature on for a session other than typing the line.

## 10. Sol has effects by default (4 December)

**Superseded for 1.0-rel** by the 8 December
[goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.2: Sol must opt in, like
other profiles. The text below is the 4 December decision as it was taken
and as the compiler still behaves at `bb980031`.

Owner decision, after §9 was built: every Sol script may use effects without
opting in; other FP-RISC modules opt in. This replaces the part of §1 and §8
that made a Sol script write `profile sol, effects.`.

- The `sol` profile carries the feature. A `.sol` file with no profile line,
  a file that writes `profile sol.`, and text given to `sol -e` or the REPL
  all have it. `profile sol, effects.` still parses and means the same.
- `base`, `extbase` and `builtin` are unchanged: off unless the line, the
  project default or `--profile=base,effects` turns it on.
- An `.fpr` module that a Sol script uses is still an `.fpr` module. It opts
  in with its own line (as `std/effect.fpr` does).
- A `.sol` file that writes `profile base.` has said it is not Sol, and is
  off.
- In Sol the effect words (`get`, `exit`, `perform`, `stage`, ...) are
  reserved again, as they were before the gate. They are ordinary names only
  in files without the feature.
- The effect pass always runs for a Sol script. The skip in §9 applies to
  native programs.
- At the import boundary a Sol file is never a plain file. The rule in §3
  now only refuses `.fpr` files without the line.

Where: `solSource` in
[compiler/Frontend/Normalize.hs](../compiler/Frontend/Normalize.hs) (what
counts as a Sol source), the initial gate in `programWith`, `profileDecl`,
and `fileHasEffects` in [compiler/Effects.hs](../compiler/Effects.hs). The
20 Sol scripts that had gained the line in §9 lost it again. Tests: the Sol
cases in group 45 of [tests/EffectsCheck.hs](../tests/EffectsCheck.hs).
