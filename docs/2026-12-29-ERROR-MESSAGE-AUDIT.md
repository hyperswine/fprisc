# FP-RISC error messages: where the new direct style hasn't reached

Audit at `origin/main` `ef5c057` (29 Dec 2026; after the overhead-audit doc
`0d5c8aa` and several merges since). Read-only audit of message wording across
parser/frontend, inference, preconditions/Refine, measures/WCET/cost,
effects, linearity/ownership, safety, CLI, runtime, Sol VM/REPL, LSP and
stdlib. No code changed. The first pass quoted wording from source, from
`tests/conformance/*.refused` substring files and from the reader-study
cases without running a compiler. Two later passes did run one: the "Five
review cases" section, and the review of the same day at the end of this
page, which also changes the order of work.

## Short answer

Yes, there are many places. The new style is real but narrow: it lives in
**9 parse rewrites, unbound-name, argument-mismatch, the linearity repair
suffix, and the `(+)`-on-String hint** — roughly a dozen sites. Everywhere
else the compiler speaks one of three older dialects:

1. **Verdict-speak** — `UNPROVED (opaque: print)`, `discharged statically`,
   `outside the decidable fragment`, `occurs check (infinite type)`,
   `=== TYPE ERRORS ===` banners.
2. **Impersonal rule statements** — `Type mismatch in X. The types A and B
   do not match.`, `linear variable 'v' used 2 time(s), expected exactly 1`,
   `missing effect 'Ask' (required by …)`. Often accurate, rarely says what
   to do next.
3. **Terse fragments** — runtime/Sol/stdlib `Function: noun phrase`
   (`SortedMap.popMin: empty`, `open: arity`, `Map 1: not a Map 1`), some of
   which are policy or protocol and should *not* become first-person prose.

The split is by genre, not age. Messages that explain a rule (effects
capability errors, ownership fates, removed-name advice) are already plain
and repair-oriented. **Verdicts and reports** (cost, WCET, precondition
notes, safety) and **frames** (banners, panic wrappers, mismatch headlines)
are where the awkward/complex wording concentrates — and frames are what
every user sees on every failure.

## What the "new personal / direct style" is, in-tree

There is no style-guide doc. The style is defined by examples and by the
reader study that validated them:

- **First person, plain words, point at the mistake, say what to do next.**
  `I expected a period after this definition. Add `.` here before the next
  definition.` (`compiler/Frontend/Diagnostics.hs:106`); the eight siblings
  at `:118,148,150,152,154,156,158,160` (semicolon, closing quote/bracket/
  brace/paren, `then`, `else`).
- **Expected vs found, in that order.** `I expected Int here, but this
  argument has type String.` (`compiler/Infer/Unify.hs:126`);
  `I can't find 'totl' in scope. Did you mean 'total'?`
  (`compiler/Infer.hs:469-470`, suggestion only when unambiguous).
- **Fact, then repair.** The four messages reworded 25 Dec after the reader
  study (`5ff904e`, `docs/2026-12-25-READER-STUDY.md`): linearity count
  followed by "The first use takes the value, and after it the name holds
  nothing: remove the other use(s), or go on with a value the first use
  returns" (`compiler/Ownership/Shape.hs:391-392`); `(+)` on String followed
  by how text is built (`Unify.hs:131-133`); missing `;` found by trying the
  repair and pointing at the step, instead of `unexpected '.'` one line late
  with a 30-token list.
- **Evidence it works:** reader study, 22 refused programs, small model, no
  context: repaired 18/22 with the old messages, 22/22 after the four
  rewordings (with the caveat, stated in the doc, that the new words were
  written with the failing answers in view; two held cases were spent).
- **Repair suggestions are verified where possible:** the period/semicolon
  rewrites reparse the file with the insertion before suggesting it
  (`Diagnostics.hs:102-118`). That is part of the style: only suggest a fix
  the compiler has checked, or one that is locally unambiguous.
- **Names as the user wrote them:** `asWritten`/`unhashed`
  (`compiler/Diagnostic/Syntax.hs:42-77`) strip module hashes and restore
  aliases, because "`Sub` and `Sub` do not match" helps nobody.

Two neighbouring policies bound the style:

- **Stdlib/runtime failures** are governed by
  `docs/2026-12-25-STD-ERROR-POLICY.md`: `error` names the function and the
  rule; outside-world failures are `Err` reasons in words; `Result.context`
  prefixes a label (`saving the cart: disk full`), so `Err` reasons should
  stay lower-case fragments that read well after a label. For this slice
  the migration is *add the value and the remedy inside the existing shape*,
  not first-person sentences.
- **Protocol tokens are not prose:** `"dead actor"`, `"mailbox full"`,
  `"deadline"`, `"empty"`, `"stale"` are compared with `==` in std
  (`std/actor.fpr:84,214,231,266` etc.) and produced identically by native
  and Sol. Rewording them is an API change needing a typed reason.

## Inventory

Counting method: one template = one distinct user-facing message
construction/branch (parameterised variants sharing a sentence frame count
once; shared repair suffixes count once). Internal invariants, opt-in
optimization remarks, help text and trace output excluded. Counts are
±~5% under any reasonable collapsing rule, and slices overlap on linearity
(counted in both the frontend and the linearity audit), so do not sum the
rows into a single total.

| Area | Templates | New/direct | Mixed/plain-old | Old/awkward |
|---|---:|---:|---:|---:|
| Syntax/frontend (9 friendly rewrites + raw Megaparsec fallback family + lexer/parser fails) | 54 | 26 | 18 | 10 |
| Inference/unify/operators/coverage | 56 | 16 | 29 | 11 |
| Linearity/ownership (incl. ~20 ownership fate phrases) | 77 | 55 | 22 (mixed+old) | — |
| Preconditions/Refine | 32 | 14 | — | 18 |
| Safety/measures/productivity | 40 | 12 | — | 28 |
| Cost verdicts/WCET (incl. ~22 manifest validation) | 92 | 30 | — | 62 |
| Effects/capabilities | 65 | 45 | — | 20 |
| CLI refusals/banners | ~55 | 12 | ~29 | 14 |
| Runtime (`runtime/*.c,*.inc`) | 346 | 10 | 318 | 15 (+3 protocol) |
| Sol VM/REPL (`sol-vm/Sol/**`) | 497 | 15 | 300 | 182 |
| LSP own wording | 58 | 6 | 46 | 6 |
| Std panics / `Err` reasons | 82 / 258 | 1 / 3 | 76 / 210 | 5 / 40 (+5 protocol) |

Notes on the big numbers: roughly a third of runtime templates are machine
invariants a typed program should never reach; Sol's awkward count includes
internal families (`JitSSA: …` ×24) but its user-reachable `vmPanic` subset
is still 88/192 awkward, driven by the `arity`/`bad args` family. Strict
first-person wording exists at only **11 compiler sites** (the 9 parse
rewrites, unbound name, argument mismatch) and **zero** sites in
preconditions/WCET/effects/linearity/safety/CLI/runtime/Sol/stdlib — the
one grep hit in Sol is a string *matcher* for the frontend's message
(`sol-vm/Sol/Main.hs:677`).

Terminology is inconsistent for the same concept, which reads as complexity
even when each message is locally clear:

- One mechanism, six words: precondition / `require` / requirement violated
  / `ensures` / postcondition violated / refinement failed — which one the
  user sees depends on the internal path (`compiler/Precond.hs:718-766,
  1650,1679,1896`, `compiler/Frontend/Paths.hs:474`).
- "The checker couldn't establish it", at least nine words: opaque / `ω` /
  unknown / unbounded / unproved / not proved / not verified / cannot be
  verified / not derivable / not proven productive.
- Success: `PROVEN` (cost) vs `bounded` (WCET) vs `discharged` (precond) vs
  `verified` (measure).
- Linear value / owned value / owner / single-use, used interchangeably.
- Haskell leakage: `show`n lists (`["v"]`), `(s)` plurals, `time(s)`,
  `<layout …>`, free type variables named by internal id.

## Worst offenders, ranked by user impact (frequency × confusion)

### 1. Frames every failure wears: banners and panic wrappers

`=== TYPE ERRORS ===` etc. — `compiler/Compiler/Editor.hs:58` (`titled`),
13 titles, 17 call sites in `compiler/Compile.hs` (`TYPE ERRORS` :277,
`PRECONDITION: ERRORS`, `SIG/STRUCT: ERRORS`, `COST: ERRORS`,
`SAFETY: the safe/unsafe line` :1036, `TYPEID COLLISION …` :1069,
`LINEARITY: ERRORS` :1104…), duplicated as literals in Sol
(`sol-vm/Sol/Main.hs:752-1048`, incl. `=== TYPED CORE: ERRORS ===`).
Section names name compiler phases, not the user's mistake; the messages
underneath are often fine. Same family: `*** FPRISC PANIC [actor N] ***`
(`runtime/prims.inc:356`) and `*** SOL PANIC: … ***`
(`sol-vm/Sol/Hal.hs:60`, re-implemented and re-applied at four print
sites) — "PANIC" for ordinary program errors like division by zero. And
the editor fallback `Compiler check failed; see compiler output for
details.` (`Editor.hs:94`) — in editor mode there is no other output; it
sends the user nowhere, and LSP special-cases it
(`lsp/server/compiler-check.js:601`).

### 2. Raw Megaparsec fallback for most syntax errors

`compiler/Frontend/Diagnostics.hs:125`: anything outside the 9 friendly
rewrites' narrow guards prints `unexpected 'x', expecting …` with a long
token list and no repair. Reader study: 5 of 10 parser cases still raw.
Current fall-throughs include missing `|` between case arms, `=>` for
`->`, `[1, 2, 3;`; conformance has `unexpected '_'` for `__x = 1.` and
`unexpected 'a'` for `"\a"` — neither says what rule was broken. Sibling:
identifier-case messages (`compiler/Frontend/Lexer.hs:139,157`
`expected simple lowercase identifier` / `expected uppercase identifier`,
`Parser.hs:487`) name no found token and are actively misleading when the
real mistake is a missing period earlier (the study's signature case).

### 3. Type-mismatch core: no direction, jargon contexts, arity invisible

`compiler/Infer/Unify.hs:127-135`: `Type mismatch in <ctx>. The types A
and B do not match.` No expected/found direction, no repair (except the
String-`+` case), and `<ctx>` is often internal vocabulary: `statement`,
`let pattern`, `case scrutinee`, `force`, `numeric default`,
`keyed-list fold`, `struct S field .f vs sig …`. Two concrete harms:
`add 1 2 3` produces in substance "The types Int and Int -> a do not
match" — never "too many arguments"; a signature/body disagreement
doesn't say which side to change. Even the one new-style sentence is
hybrid: `Type mismatch in application of double. I expected Int here, but
this argument has type String.` — old headline + first-person sentence,
and no argument position. Related jargon: occurs check
(`Unify.hs:139,164,176` — `occurs check (infinite type)`, neither type
shown), record fields (`:154` `closed record has no field .nme`, no field
list or typo suggestion; inconsistent with `:173`), unknown constructor/
sig with no suggestion (`compiler/Infer.hs:100,1231` — `unknown sig`),
coverage (`compiler/Exhaust.hs:84` `case: not exhaustive -- …`, vague
variants, and an always-appended parenthesize hint that misleads in the
common case), operator-not-defined with no alternative and `carrier of
sig` jargon (`compiler/Infer/Operators.hs:542,565,581,592`), float
equality/render buried in `tid-directed … raw bits … (v1)`
(`Operators.hs:106,114,473,503,521`).

### 4. Cost/WCET verdicts: the headline promises, in caps-lock jargon

`compiler/Cost.hs:772-775` mints `PROVEN` / `CONDITIONAL (holds while
every Int stays small; …)` / `OVER (…)` / `UNPROVED (opaque: …)`, and that
line *is* the build error (`compiler/Compiler/Compile/Cost.hs:70-72,131`):
`f: declared work <= 3   derived ω(print) + 1   UNPROVED (opaque: print)`
— `opaque` and `ω` unexplained in the error, nothing says raise the bound,
price `print` in a manifest, or restructure. `Unproved` reasons
(`Cost.hs:670-679`) are solver-internal: `unknown signed value:`,
`unsupported resource inequality` — no parameter named, no repair.
`Compile/Cost.hs:85` `UNPROVED (no result-size lemma; annotation is not
used)`; `:118-121` `parametric: bound the parameters…`, and `UNPROVED`
printed on a *passing* line when there is no budget. WCET:
`compiler/Wcet.hs:278,286` `UNBOUNDED` + fragments from
`compiler/Wcet/Image.hs` (`:324` `the loop at 0x… has no verified
measure`, `:144` `an indirect jump at … (jalr …)`, `:288` `control
reaches 0x…, which is not code`) — hex addresses, no source name, no
repair, despite this being the flagship output in
`docs/2026-12-12-FPR-WCET.md:25`. (The WCET assumptions prose at
`Wcet.hs:262-301` is good and should be the model.)

### 5. Preconditions: refuted frame has no repair; summary speaks prover

`compiler/Precond.hs:740-745`: `small requires (n < 10, given 12), which
is false here` — offending value smuggled into the predicate text, no
"change the argument / guard it / widen the precondition". The unproved
sibling (`:759-766`) *does* give the repair, making the silence
conspicuous; these are 2 of the 3 precondition reader cases, so impact is
proven. The per-site notes and summary every `fpr check` user sees are
prover vocabulary: `discharged statically`, `runtime trap (builtin)`,
`precond: 14 obligations: 9 discharged, 4 runtime-checked, 1 builtin
traps` (`Precond.hs:718-726`, `compiler/Compile.hs:955-968`).
Declaration errors: `outside the decidable fragment` (`Precond.hs:603` —
the single worst phrase found; it doesn't say what *is* allowed, though
the site knows), `precondition atom` (`:609-610`), `free predicate names
are not supported` (`:634-636`).

### 6. Safety: accusation first, paste-ready repair behind an env var

`compiler/Safety.hs:256`: `spin is unsafe (recursive) but has no explicit
`spin : unsafe ...` signature` — reads as an accusation, never mentions
the other repair (add a measure), and the paste-ready signature the
compiler already computes (`Safety.hs:288`) prints only under
`FPR_UNSAFE_SUGGEST` (`Compile.hs:1035-1038`). Every recursive function a
newcomer writes hits this. Siblings: `declared unsafe but the analysis
finds it safe … (or keep it only if the WCET is opaque…)` (`:259`),
caps `MUTUAL` (`:501`), `FLOOR … not derivable` (`:645`, repair excellent,
words not), `delta 1, need <= -1` (`:647`), `outside the linear fragment
… not a structural descent` (`:651`), and the productivity cluster
(`compiler/Productivity.hs:171,181,264,290-414`: `unguarded recursive
occurrence in CoType…`), which surfaces compounded as `not proven
productive: …`.

### 7. Linearity/effects: good repairs appended to old frames

The reader-study suffix is in place, but the head is still
`linear variable 'v' used 2 time(s), expected exactly 1`
(`compiler/Frontend/Linearity.hs:540`, five sites, variants drift:
`expected 1` vs `expected exactly 1`). `show`n lists in user output:
`guard uses linear variable(s) ["v"] (guards may re-evaluate on
fallthrough)` (`:269`, also `:358,440,995`,
`compiler/Ownership/Shape.hs:624`). Caps/passive: `a linear value is
DISCARDED by _` (`:290`). Jargon with no repair: `open row` (`:297`,
`Shape.hs:625,628,636`), `delay cannot capture linear value 'v'` (`:448`
— the comment knows why, the message doesn't say), `duplicates or
discards its argument` (`:768-788` — the checker knows which, says "or").
Effects equivalents: `operation 'E.op' expects N argument(s), got M`
(`compiler/Effects.hs:2338,2355,2369`), `unknown effect 'Askk'` with no
did-you-mean (`:2139-2148`; the suggestion machinery exists for inference
names, unused here), transitive `missing effect 'Ask' (required by
'askName' via 'greet')` (`:2546-2548`) with none of the exact repair the
local version gives (`:2319,2347`).

### 8. CLI/imports: no suggestions where they are obvious

`unknown subcommand` dumps 40 lines of usage, no did-you-mean for `fpr
chek`; unknown options suggest only for 6 retired spellings, not typos
like `--no-safty` (`app/Main.hs:143-145`, `compiler/Compile.hs:87`,
`compiler/Compiler/CommandLine.hs:73-80`). `use: no such module file:
std/lsit.fpr (nor in .fpr/deps, nor …)` (`compiler/Modules.hs:281`) names
places searched but offers no near-miss; module cycle names one file, not
the cycle (`:358`); three copies of import wording (native, Sol
`sol-vm/Sol/Mod.hs:65`, `Sol/Main/Imports.hs:100`) drift. Profile mismatch
has no remedy unlike its sibling (`Compile.hs:513` vs `:514`); typed hole
`got into a typed hole, ?n : t` (`:980`) doesn't say replace it;
compiler-internal failures (`layer: … std/layer-identities.tsv has no
row…` `:625`, `compiler inference evidence: capture missing` `:986`)
present as the user's fault with no "this is a compiler bug, report it".

### 9. Runtime/Sol/stdlib: bare fragments and missing values

Sol HAL arity family: `open: arity`, `writeAll: bad args`, `invalid
arguments` — dozens of sites (`sol-vm/Sol/Hal.hs:934-1420`,
`sol-vm/Sol/VM.hs:654,666,688,713-714` `APPLY:`/`HCALL:`/`JZ:` internals).
Mostly unreachable from checked code — which is why, when reached, the
user needs "compiler/VM bug" + what was expected. `Map 1: not a Map 1`
(`runtime/vec.c:1568`, Sol twins; `Vector.Lin.freeze: not a Vector 1`
`:799`) — surface syntax leaking, looks like a typo. Most-seen runtime
failure leads with jargon: `precondition violated: String.at requires
(i >= 0 and i < 4), got i=9` (`runtime/prims.inc:875-878` + 7 twins
native/Sol) — values present, plain fact buried. Bare `division by zero`
(`prims.inc:901,928`, twins) vs the model Int-overflow message
(`prims.inc:886`: operands, range, "I64 is the type that wraps"). Std
bare nouns: `SortedMap.popMin: empty` (`std/sortedmap.fpr:194`),
`Live: unflattened command`, `View: invalid cached fragment shape` ×3;
std CLI `unrecognized option: --verbse` with no known-options suggestion
(`std/cli.fpr:46` — the library other programs' CLIs inherit); range
messages that state the range but never the value given
(`std/view.fpr:666-722`, `std/game.fpr:471,486`). REPL adds a redundant
`[repl] input rejected` after every parse error
(`sol-vm/Sol/Main/Repl.hs:135`). LSP unresolved names explain the
implementation instead of the fix: `Cannot resolve 'lst' (best-effort
source scan).` (`lsp/server/server.js:1148,1282,1297`).

## Before → after: top rewrites

Grouped; all in the new voice (point at mistake, expected vs found, next
step), except runtime/stdlib which keep the policy shape and gain values.

**Parser/frontend**

1. Raw parse (`Diagnostics.hs:125`, extend `explain`):
   `unexpected '|' …expecting…` → `I expected `|` between case arms here.
   Write `| _ -> "many"`, or end the case with `.` after the last arm.`
   `=>` → `I expected `->` after the parameter here, not `=>`. Write
   `fn x -> x + 1`.` · `"\a"` → `I don't know the escape `\a` in this
   string. The escapes are `\n \t \r \0 \{ \} \" \\` and `\xHH`.` ·
   `__x` → `A name may start with one `_`, not two. Rename `__x` to `_x`
   or `x`.` (Verify insertions reparse, per existing pattern.)
2. Identifier case (`Lexer.hs:157`): `expected uppercase identifier` →
   `I expected a type name here (starting with a capital, like `Int`),
   but I found `add`. If the line above is a signature, it may be missing
   its final `.` — add `.` at the end of that line.`

**Types/names/coverage**

3. Arity (`Unify.hs:101-135`): `Type mismatch in application of add. The
   types Int and Int -> a do not match.` → `I expected `add` to take 2
   arguments, but this call gives it 3. Remove the extra argument `3`, or
   check that `add` is the function you meant.`
4. Declared type: `Type mismatch in declared type of label. The types
   String and Int do not match.` → `The signature of `label` promises
   `String`, but its definition gives `Int`. Change the signature to
   `Int`, or change the body to give a `String`.`
5. Argument mismatch (`Unify.hs:126,135`): drop the headline →
   `I expected `Int` for this argument of `double`, but it has type
   `String`. Pass a number, or convert the text first.`
6. Occurs (`Unify.hs:139`): `occurs check (infinite type)` → `I can't give
   `x` a type here: `x x` uses `x` as a function that takes itself, so its
   type would have to contain itself forever. Check for a missing argument
   or a wrong name.`
7. Record field (`Unify.hs:154`): `closed record has no field .nme` →
   `I can't find a field `.nme` on this record. Its fields are `name`,
   `age`. Did you mean `.name`?`
8. Unknown constructor/sig (`Infer.hs:100,1231`): → `I can't find a
   constructor `Circel` in scope. Did you mean `Circle`?`
9. Coverage (`Exhaust.hs:84`): `case: not exhaustive -- no arm matches
   Dot` → `This `case` doesn't cover `Dot`. Add an arm for it, like
   `| Dot -> …`, or a catch-all arm `| _ -> …`.` (Drop the always-on
   parenthesize hint; show it only when a nested case is present.)
10. Operator/carrier (`Operators.hs:565,592`): `(%) is not defined for
    F64 (Int/Numeric has it)` → `I can't use `%` on an `F64` here — `%`
    is for whole numbers. Convert to `Int` first, or use `F64` division
    and rounding if that's what you meant.` · `(+) used at carrier of sig
    Numeric, which lacks it` → `` `Numeric` doesn't declare a `(+)` for
    `s` to use here. Add `+` to `Numeric = Sig { … }`, or give `s` a type
    whose signature has one. ``
11. Float equality (`Operators.hs:473`): `structural equality is
    tid-directed and floats are raw bits -- … (v1)` → `I can't compare
    `(Int, F64)` values with `==` as a whole, because the `F64` part needs
    its own comparison. Compare the parts separately, using `F64.==` for
    the float.`

**Preconditions/cost/WCET/safety**

12. Refuted precondition (`Precond.hs:745`): `small requires (n < 10,
    given 12), which is false here` → `I expected n < 10 here, because
    small requires it, but this call gives n = 12. Change the argument,
    guard the call (if n < 10 then small n else …), or widen small's
    precondition.`
13. Precond summary (`Compile.hs:955`): `precond: 14 obligations: 9
    discharged, 4 runtime-checked, 1 builtin traps` → `preconditions: 14
    to check — I proved 9, 4 get a check when the program runs, 1 stops
    the program if it fails.`
14. Decidable fragment (`Precond.hs:603`): → `I can't check the
    precondition n * n > 0 on f: a precondition is comparisons (<, <=, >,
    >=, ==, !=) over parameters, integers, len p and + - *, joined by
    and/or. Rewrite it in that form, or check it in the body with
    require.`
15. Cost UNPROVED (`Cost.hs:775`): `f: declared work <= 3   derived
    ω(print) + 1   UNPROVED (opaque: print)` → `I can't prove f's declared
    bound work <= 3: I derived ω(print) + 1, and I have no price for
    print. Give print a price in a manifest (--manifest=FILE), raise the
    bound, or take the call to print out of f.` (Keep `UNPROVED` as the
    machine token in `--cost`/JSON; WCET JSON already separates
    `verdict`/`reason`, `Wcet.hs:326-340`.)
16. Cost OVER (`Cost.hs:773`): `OVER (constant: derived 3, declared 1)` →
    `f's declared bound is too small: I derived 3 where you declared 1.
    Raise the bound to at least 3, or make f cheaper.`
17. WCET unbounded (`Wcet.hs:286`, `Image.hs:324`): `collatz   UNBOUNDED
    the loop at 0x8000449c in fpr_fn_collatz has no verified measure` →
    `collatz   no bound — I found a loop I can't count: it has no measure
    I could verify. Give collatz a measure that decreases each turn (and
    make the recursive call a tail call), or mark it unsafe if no bound
    is needed.`
18. Unsafe marker (`Safety.hs:256`): `spin is unsafe (recursive) but has
    no explicit signature` → `spin calls itself, so I can't bound how
    long it runs. Either give it a measure that decreases at each call, or
    say so in its signature — add: spin : unsafe Int -> Int .` (Always
    print the computed suggestion; drop the env-var gate.)
19. Measure floor/delta (`Safety.hs:645,647`): `its FLOOR … is not
    derivable` → `…nothing here shows it stays >= 0, so the recursion
    might not stop. Add a base clause…` · `(delta 1, need <= -1)` → `At
    this call to f the measure goes up by 1; it has to go down by at least
    1 every call. Pass a smaller argument, or choose a different measure.`

**Linearity/effects**

20. Count frame (`Linearity.hs:540`, keep existing advice): `used 2
    time(s), expected exactly 1` → `I expected 'v' to be used once, but it
    is used 2 times. The first use takes the value…` (0-use: `…but it is
    never used.`) One pluralising helper collapses five sites; replace
    `show` lists with backticked names everywhere.
21. Guard/branches (`Linearity.hs:269,440`): `guard uses linear
    variable(s) ["v"] (guards may re-evaluate on fallthrough)` → `This
    guard uses 'v', but a guard can run again when a later clause is
    tried, and 'v' can only be taken once. Test a plain value in the
    guard, and use 'v' in the clause body.`
22. Missing/unknown effect (`Effects.hs:2546,2140,2355`): `missing effect
    'Ask' (required by 'askName' via 'greet')` → `I expected effect 'Ask'
    to be in scope here: 'greet' needs it (through 'askName'). Add
    '| effect Ask' to this function's signature, or handle it here…` ·
    `unknown effect 'Askk'` → `I don't know an effect called 'Askk'. Did
    you mean 'Ask'? If it is new, declare it first.` · `handler … missing
    operation(s): name, age` → `This handler for 'Ask' has no arm for name
    or age. Add an arm for each…`

**CLI/runtime/Sol/stdlib/LSP**

23. Banner/fallback (`Editor.hs:58,94`): `=== TYPE ERRORS ===` → drop, or
    `I found 2 type errors:` · `Compiler check failed; see compiler
    output for details.` → `I refused this file but have no specific
    diagnostic for it — that is a compiler bug. Please report it with this
    file.`
24. CLI/import suggestions (`app/Main.hs:143`, `Modules.hs:281,358`):
    `unknown subcommand \`chek\`` + usage → `fpr: I don't know a
    subcommand called \`chek\`. Did you mean \`fpr check\`?` ·
    `use: no such module file: std/lsit.fpr…` → `I can't find the module
    "std/lsit" (looked beside this file, in .fpr/deps, and in $FPR_HOME).
    Did you mean "std/list"?` · cycle → `These modules use each other in
    a cycle: a.fpr → b.fpr → a.fpr. Break the cycle by moving the shared
    definitions into a third module.`
25. Panic wrapper/arity (`Hal.hs:60,934`): `*** SOL PANIC: open: arity
    ***` → `sol: \`open\` was called with the wrong number of arguments —
    that is a compiler/VM bug, not something your script can fix. Please
    report it.` Ordinary traps lose the wrapper: `actor 3 stopped:
    division by zero`; keep a greppable marker only for true machine
    invariants (`fpr_cpanic`), where PANIC is accurate.
26. Runtime precondition/division (`prims.inc:875,928` + Sol twins, in
    lockstep): `precondition violated: String.at requires (i >= 0 and
    i < 4), got i=9` → `String.at: index 9 is outside a string of length
    4` (same length class, values kept) · `division by zero` →
    `division by zero: 10 / 0` where operands are in hand.
27. `Map 1` (`vec.c:1568,799`): `Map 1: not a Map 1` → `Map.Lin.get: this
    is not a linear map`; `Vector.Lin.freeze: not a Vector 1` → `…: not a
    Vector`.
28. LSP/stdlib/REPL: `Cannot resolve 'lst' (best-effort source scan).` →
    `I can't find 'lst' in scope. Did you mean 'List'?` ·
    `unrecognized option: --verbse` (`std/cli.fpr:46`) → `I don't know the
    option --verbse. Did you mean --verbose?` ·
    `SortedMap.popMin: empty` → `SortedMap.popMin: called on an empty map`
    · delete `[repl] input rejected`.

## Five review cases for direct wording

The first four cases were reproduced with `fpr check`. The fifth comes from
inspection of the module loader. Start with the integer call and the case
alternatives. Both diagnostics can point directly to the offending expression.

- **Calling an integer.** With `n = 3.` and `main = n 4.`, the checker
  says “The types Int and Int -> t16 do not match.” Suggested wording:
  “I can’t call `n` because it’s an `Int`. This call needs a function.”
  Use this when the callee already has a known non-function type. An
  extra argument to a known function is the separate arity case in item 3.
  [Application checking](../compiler/Infer/Unify.hs)
- **A name bound in only one case alternative.** For
  `f x = case x of Some a | None -> a.`, the parser prints
  `["a"] vs []` and places the caret on the final period. Point at
  `None` and say “`Some a` binds `a`, but `None` doesn’t. Give `None`
  its own case arm so you can choose what it returns.”
  [Pattern parser](../compiler/Frontend/Parser.hs)
- **Passing a function to itself.** The reproduction for item 6 is
  `apply f = f f.`, which reports `application of f: occurs check (infinite type)`.
  Suggested wording: “I can’t infer a type for `f`. Passing `f` to itself
  would require its type to contain itself.” Use this explanation only
  when the expression shows self-application. Other infinite types need
  an explanation grounded in the expression that produced them.
  [Type unification](../compiler/Infer/Unify.hs)
- **Requesting an undeclared linear form.** Declare `Packet = Type (Mk Int).`
  and use `Packet 1` in a signature. The checker says “`Packet 1` names
  nothing” and puts both repairs in parentheses. Suggested wording:
  “`Packet 1` asks for the linear form of `Packet`. Only `Packet` is
  declared. Use `Packet` here, or declare a linear form with `Type 1`.”
  [Linear form resolution](../compiler/Frontend/LinearForms.hs)
- **An import cycle.** The loader detects a repeated path on its active
  import stack and prints `use: module cycle through <path>`. For the
  cycle rewrite above, show the segment from the first visit to the
  repeated module, in import order. For example, if `Main` imports `A`
  and the cycle closes at `A`, say “I can’t load `A` because its imports
  form a cycle” and show `A → B → C → A`.
  [Module loader](../compiler/Modules.hs)

## Shared infrastructure: how migration can be systematic

The plumbing mostly exists; producers don't use it uniformly. That is the
main finding for planning: this is not 1,000 string edits.

- **Structured diagnostics exist but are coarse and bypassed.**
  `compiler/Diagnostic/Syntax.hs:14-25`: ~18 codes, 3 facts
  (`UnknownName`+suggestion, `ArgumentMismatch`, `ConflictingTypes`).
  Most inference errors default to `InferenceError`
  (`compiler/Infer/Unify.hs:50-51`), so operator-undefined, occurs,
  record-field, arity, float and layout errors are indistinguishable by
  code. Effects/linearity/safety emit `Diagnostic` (usually no offset;
  location falls back to definition line/token search,
  `compiler/Diagnostic/Render.hs:28-38,83-93`). **Precond and Cost return
  bare `[String]`** and are anchored by parsing the `"in NAME: "` prefix
  back out of the prose (`Render.hs:68-81`). Highest-leverage change:
  a code + fact per family (`PreconditionFact {callee, predicate, given}`,
  `BoundFact {declared, derived, unpriced}`, arity, coverage witness…),
  rendered to a sentence in one place. Then rewording is a renderer edit,
  expected/found is structured for the editor, and wording changes stop
  breaking anchoring. Note the coupling until then: `tokenPosition`
  (`Render.hs:81-101`) extracts tokens from message prose, so rewording
  headlines/quoted names can silently degrade locations.
- **One verdict renderer.** `Cost.renderVerdict` (`Cost.hs:770-775`) is
  where caps verdicts are minted, but `Compile/Cost.hs:85,116-121` and
  `Wcet.hs:278-286` re-mint their own. A shared verdict module — plain
  sentence + repair for humans, caps word kept as stable machine token for
  `--cost`/JSON — migrates ~15 templates at once, and one gloss ("I can't
  prove … because …") replaces the nine "couldn't establish it" words.
- **Advice combinators already work; generalise them.**
  `Ownership/Shape.hs:383-395` (`demandUse`/`useAdvice`/`heldNote`),
  `Linearity.consumeIt`, `Effects.mkMissingMsg` provenance,
  `Precond` unproved repair clause, `Cap.missing` (`sol-vm/Sol/Cap.hs:180`,
  the Sol model), runtime trap helpers (`trap_at`/`fpr_trap_index`/
  `int_overflow`, `runtime/prims.inc:822-901` — one edit rewords every
  index/overflow failure, Sol twins in the same commit). Pattern: frame
  (I expected X, found Y) + why + repair, assembled per family; one
  pluralising/list-rendering helper kills every `(s)`/`time(s)`/`show`.
- **Parse `explain`/`friendly` is the pattern to extend**
  (`Diagnostics.hs:89-166`): parser expectations, never pretty-printed
  wording; structured diagnostic and CLI sentence identical; repair
  verified by reparse. `tests/Diagnostics.hs:100-135` already asserts
  code + span + shared message + no `"expecting "` per friendly case —
  extend that table per new rewrite.
- **Suggestion machinery exists, unwired:** `suggestName`
  (`compiler/Infer.hs:654-678`) for names; needs wiring to record fields,
  constructors, sigs, effects/coeffects, CLI subcommands/options, module
  imports, std/cli options — one edit-distance helper, ~7 call sites.
- **Banners are load-bearing text.** LSP `parseReport`
  (`lsp/server/compiler-check.js:215,221-243,249`) regex-parses
  `=== … ===` and prefixes; Sol's trial-compile classifier
  (`sol-vm/Sol/Main.hs:656-686`) matches banner prefixes and
  `"I can't find '"`. So: structured diagnostics for remaining legacy
  gates first, then drop banners + check-failed fallback + LSP scraping
  together. Sol should also reuse `Editor.refusal`/`titled` instead of
  printing banner literals, halving sites and stopping host drift.
- **Runtime constraints keep text short:** death reasons stored in
  `char why[160]` (`runtime/fpr.h:1083`), trap buffers 192–256 bytes,
  every literal is bytes in a bare-metal image, trap text becomes another
  actor's `Err "dead actor: <why>"` and a supervisor parses that prefix.
  Prefer one template with values over per-site prose, ≲150 chars, keep
  formatting in trap helpers (failure path only; WCET/fuel unaffected).
  Protocol tokens (above) must not be reworded as prose.
- **Tests lock old wording:** 143 `tests/conformance/*.refused` substring
  files (17 lock `used N time(s)`, 7 `Type mismatch`, 51 touch
  precond/WCET/effects/linearity/safety). Keeping a stable core phrase per
  message minimises churn; substrings update in the same change.
  `tests/Diagnostics.hs` is the place for lint-style checks (every
  template has a repair clause; no `(s)`; no `show` list). The reader
  study harness (`tests/readers/`) can measure each family — with fresh
  held cases, since two were spent tuning linearity/`+`.

## Suggested order

Superseded by "Order after the review" at the end of this page. Kept as
first written.

1. **Frames:** structured diagnostics for legacy gates → drop banners,
   check-failed fallback, panic wrappers (runtime/Sol print sites
   together), LSP text scraping. Touches every failure.
2. **Parse fallback families** (case-bar, arrow, bad escape, `__x`,
   identifier-case with found token) via `explain` + repair verification.
3. **Mismatch core:** arity detection, drop `Type mismatch in CTX.`
   headline, plain context clauses, argument position, variables named
   `a, b` in order (`prettyAsWritten`). One producer fixes the commonest
   type error everywhere.
4. **Verdict renderer** for cost/WCET/precond summary + refuted-precondition
   repair + always-print safety suggestion. The headline-feature messages.
5. **Suggestions everywhere** (fields, constructors, effects, CLI, imports,
   std/cli) + coverage sentences.
6. **Linearity/effects frames:** pluralisation, `show`-list removal,
   advice before held-note, `mayCall`/`duplicates` concrete rewrites.
7. **Runtime/Sol/stdlib value-adding pass** under existing policy: trap
   templates native+Sol in lockstep, `arity` family → one helper naming
   expected arguments, `Map 1`, bare std nouns gain value+rule.
8. Add a code/fact per family as each is touched, and one reader-study
   case per family, so the next rewording is measured and is a renderer
   edit rather than another census.

## Already good — keep as models

9 parse rewrites; unbound name + suggestion; argument-mismatch sentence;
`(+)`-on-String repair; linearity `useAdvice`; removed-name advice entries
(38, frame aside); type-arity with examples (`Unify.hs:358-367`);
refutable-binding witness + rewrite (`Infer.hs:562-563`); endless-record
explanation (`Infer.hs:1014-1017`); clause-coverage witness
(`Exhaust.hs:139-141`); effects capability/stage errors
(`Effects.hs:523-524,677,1016-1022,2010-2011,2037-2038`); ownership fates
(`Ownership/Primitives.hs:150,154,170`); precond unproved repair and
record-field Refine message (`Precond.hs:489-491,762-766`); committed-bound
and reservation messages (`Compile/Cost.hs:132,148-149`); WCET assumptions
prose (`Wcet.hs:262-301`); CLI profile-line and subcommand-question
messages (`Compile.hs:513`, `app/Main.hs:144`); Sol capability grant
(`Cap.hs:180`); Int overflow (`prims.inc:886`); `View` duplicate-attribute
(`std/view.fpr:150`); REPL already-defined (`Repl.hs:147`).

## Review, 29 December 2026

A second reading against `main` at `efff5ff2`, with a compiler built from
it.

### What was checked

- About 25 of the file and line references above were opened. All match.
- Thirteen quoted messages were run through `fpr check`: extra argument,
  missing `|` between arms, `=>`, `"\a"`, `__x`, calling an `Int`, the
  or-pattern, self-application, `Packet 1`, the refuted precondition, the
  unsafe marker, the record field and `fpr chek`. All print what this page
  says.
- The count of 11 first-person sites is right (9 parse rewrites, unbound
  name, argument mismatch). So are the 17 and 7 locked test wordings.
- Not checked: the template counts in the inventory table.

### Changed since the audit

`efff5ff2` gave one raw parse case its own message: a bare statement in a
case arm (`A -> f; g | B -> h`) now says that the `;` ended the case and
names the three forms that work. It is in the block parser
(`compiler/Frontend/Parser.hs`, `armStatementMessage`), not in `explain`,
and it is not in the first person. Bring it into line when the style rule
below exists.

### Refinements

- **The ranking has no frequency data.** "Frequency x confusion" is a
  judgement. The only measurement is the reader study, and it covers parse,
  type, precondition and linearity cases. Nothing measured the banners or
  the panic wrappers, which are ranked first.
- **Frames are the riskiest place to start, not the first.** The language
  server and Sol's trial compile read the `=== ... ===` banners as text.
  They go last, after the legacy gates emit structured diagnostics.
- **A rewrite states the fact and one certain repair.** The style here is
  to suggest only a fix the compiler has checked or that is locally
  unambiguous. Several rewrites above add general advice that is neither:
  "convert the text first" (5), "use `F64` division and rounding" (10),
  "make the recursive call a tail call" (17), "move the shared definitions
  into a third module" (24). Drop such clauses. Where two repairs are both
  certain (raise the bound, or price the call), keep both.
- **Item 15 keeps the jargon it criticises.** The rewrite still prints
  `ω(print)`. Say "a call to `print`, which has no price" and keep `ω` for
  `--cost` output.
- **Where a message points matters as much as its words.** The refuted
  precondition, the unsafe marker and the record field give a line and no
  column. The or-pattern error puts its caret on the final period. Each
  family that is reworded gets its position fixed in the same change.
- **Runtime prefixes are cheap to change.** `precondition violated:` is
  matched in 8 files under fprisc's tests, tools and std, the panic markers
  in 2 each, and none in qos.

### Two things before any rewording

1. **A style rule of one page**, written the same day as
   [the diagnostic style page](2026-12-29-DIAGNOSTIC-STYLE.md): first person
   for the compiler's own refusals; expected before found; one checked
   repair; names as written; no `show` lists, `(s)` or capitals for
   emphasis; runtime and std keep the shape of the std error policy. Without
   it each family drifts again.
2. **Fresh reader cases.** The 18 to 22 result was tuned on the failing
   answers. Add held-out cases for a family before rewording it, run the
   study on the old words, then on the new.

### Order after the review

1. Style rule and held-out reader cases for families 2 to 4 below.
2. **Extra argument and calling a non-function** (item 3 and the first
   review case). One producer in `Infer/Unify.hs`; the commonest type
   error; today it reads "The types Int and Int -> r22 do not match."
   **Done 29 December:** `` `add` takes 2 arguments, but this call gives
   it 3. `` and ``I can't call `n`: its type is `Int`, which is not a
   function.`` Facts `ArgumentCount` and `NotAFunction`; conformance
   `call-extra-argument` and `call-not-a-function`. Neither suggests a
   repair, because none is certain. A function passed as a parameter and
   called with too many arguments still reads as an argument mismatch at
   the caller.
3. **Refuted precondition** (item 12): values out of the predicate text,
   one repair, a column. Two of the three precondition reader cases.
   **Done 29 December:** `` `small` requires `n < 10`, which is false
   here: this call passes `12` for `n`. `` The predicate and the argument
   are said apart, the clause about the argument is left out when it is
   the parameter's own name, and no repair is suggested, because the
   argument, a guard and the precondition may each be the thing that is
   wrong. The caret is on the call when that is certain: the one use of
   the callee followed by the quoted argument, or the only use in the
   definition. Otherwise it is the statement, branch or arm around the
   call, or the definition's line. Left as they were: the `require` and
   `ensures` forms, which still give the definition's line when the site
   is a binding, the unproved forms, and an operator such as `(!)`, whose
   site has no name to look for. Conformance `precond-refuted-call`.
4. **Raw parse families** (item 1) through `explain`, each repair verified
   by a reparse: missing `|`, `=>`, bad escape, `__x`, and the or-pattern
   that binds a name in one alternative.
   **Done 29 December.** Codes `MissingCaseBar`, `WrongArrow`,
   `UnknownEscape` and `BadName`:
   - A missing `|`: ``I expected `|` before this case arm. Every arm
     after the first starts with `|`. Add `|` here.`` The `|` is tried
     before each word of the line; "Add `|` here" is said only when one
     place makes the file parse, and the caret is then on that place.
   - ``I expected `->` here, not `=>`. Write `->`.``
   - A bad escape names itself and lists the escapes the parser takes
     there, read from the parser's own expectations.
   - `__x`: "A name starts with a letter, or with one `_` and then a
     letter or a digit."
   - `[1, 2, 3;` gets the closing bracket message, after a reparse.
   - A signature with no period, which read "expected uppercase
     identifier" at its `:`, gets a period message at the end of its line,
     after a reparse and without reading the old words.
   - The or-pattern names what one side binds and points at the pattern,
     in a case arm and in a clause.
   - The case-arm statement message of `efff5ff2` now follows the style
     page.

   Not done: the reader study was not rerun on these words, and the
   identifier-case messages still name no found token where no period
   repair applies.
5. Mismatch direction for signatures (item 4) and the argument position
   (item 5).
   **Done 29 December.** A mismatch that has a direction is said once,
   with both whole types and which is which:
   ``The signature of `label` says `Int -> String`, but its definition has
   type `Int -> Int`.`` and ``I expected `Int` for argument 2 of `add`, but
   it has type `String`.`` The "Type mismatch in ..." headline is gone
   from both. A mismatch inside an argument (`List Int` against
   `List String`) used to print its two leaves with no direction and now
   reads the same way. The two types share one naming of their variables.
   Fact `DeclaredMismatch`. Mismatches with no direction (an operator, a
   case arm, a list element) keep "Type mismatch in X. The types A and B
   do not match."
6. Suggestions for fields, constructors, effects, subcommands, options and
   imports, on the existing `suggestName`.
   **Done 29 December.** One helper, `compiler/Diagnostic/Suggest.hs`,
   answers "which one name is a single slip away" for every family, and
   answers nothing when two names are that near or the name has under
   three letters. What each family now says:
   - A record field: ``The record here has no field `nme`: its fields are
     `name` and `age`. Did you mean `name`?`` The fields are those the
     record had when the two rows met. "Did you mean" is said only for a
     projection, where the program asked for the field by name; where a
     record is passed with a misspelt field either side may be the wrong
     one, and the message says ``…`nam` is spelled almost the same.``
   - A constructor in a pattern: ``I can't find a constructor `Sqare` for
     this pattern. Did you mean `Square`?``
   - A type in a signature keeps its sentence and adds the guess:
     ``unknown type Strng: no declaration, import or alias names it. Did
     you mean `String`?`` A sig named by a parameter: ``I can't find a sig
     `Clos` for the parameter `s`. Did you mean `Close`?``
   - An effect, a coeffect and an operation: ``I can't find an effect
     `Askk`. Did you mean `Ask`?`` and ``The effect `Ask` has no operation
     `aks`. Did you mean `ask`?``
   - A subcommand: ``fpr: unknown subcommand `chek`. Did you mean `fpr
     check`?``, without the 40 lines of usage, which still follow a word
     near nothing. `fpr pkg` does the same.
   - An option of `compile`, `check`, `test`, `new`, `describe`, `wcet`
     and `watch`: ``unknown option --no-safty. Did you mean
     `--no-safety`?`` An option with a value keeps it: `--targt=x64` is
     answered with `--target=x64`. `compile`'s spellings are a list beside
     its parser (`compileOptions`), and tests/CompilerOptions.hs checks
     that the parser takes each one.
   - A module file: ``use: no such module file: ./std/lsit.fpr  (nor in
     .fpr/deps, nor $FPR_HOME/std/lsit.fpr). Did you mean "std/list"?``
     The guess is the one file with a near name in the same folder, beside
     the importer or under the toolchain's home (and `sol/lib` for a bare
     name in Sol). The sentence comes after the path, which the language
     server reads out of this message.

   Left as they were: the lead words of the command-line and import
   messages ("unknown option", "use: no such module file"), which tests
   and the language server match and which step 10 rewrites; the options
   of `fpr build`, `run`, `publish` and the `pkg` subcommands, which were
   not looked at; std's `Cli.parse` (step 9). Found on the way and not
   changed: a struct that names a sig the program does not declare
   (`Nums = Struct Clse { … }`) is accepted, because the check's errors are
   kept for the prelude only (`expandStructsAndRefined` in
   `compiler/Compile.hs`); its message now has a suggestion that no
   program can reach.
7. The verdict renderer for cost and WCET, and the safety suggestion
   printed always.
8. Linearity and effects frames.
9. Runtime, Sol and std: values added under the std error policy.
10. Frames: banners, the check-failed fallback and the panic wrappers,
    together with the language server's text parsing.
