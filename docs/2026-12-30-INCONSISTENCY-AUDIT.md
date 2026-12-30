# FP-RISC inconsistencies — audit at `5aecbfb`

Date: 2026-12-30. Tree: `origin/main` `5aecbfb` ("Optimize constant
arithmetic, callback captures, product returns and Sol List.concat").
Scope: inconsistencies that could be clarified or solved — naming and
terminology drift, syntax irregularities, semantic differences between
similar constructs, profile differences, stdlib API shape, docs vs
implementation, versioning, duplicated mechanisms, config/flags.
The 2026-12-29 overhead and error-message audits are not repeated.
No builds or tests were run; claims are from code/docs reading, and
items derived from parser reading or otherwise unverified are marked
*hypothesis*. File:line citations are relative to the repo root.

Ranking is by user confusion × likelihood of hitting it, with silent
wrong behaviour first. Each item is classified **solve-code**,
**clarify-docs**, or **deliberate-leave**.

## Short answer

Yes. The sharpest items are silent: a project profile in `fpr.toml`
that native compile ignores, evaluation order that contradicts the
decided left-to-right rule for records and `|>`, spacing that changes
`-2^2`, env-var truthiness with four incompatible conventions, and
`fpr build` swallowing unknown flags. Underneath those is accumulated
surface drift: three `foldRange`s with two endpoint semantics, four
actor vocabularies, three things called "manifest", a profile
reference doc describing a removed system, and semantics docs that
disagree with the code and each other. Most individual choices are
decided and defensible; they are nowhere collected, so users meet
them one surprise at a time.

## Solve in code — silent or wrong behaviour

### 1. `fpr.toml` profile language is parsed, reported, then ignored by native compile — M
A project declaring `profile = "extbase"` does not give its
profile-less files that profile; only the features half takes effect.
`sol-vm/Project.hs:86` documents `mProfile` as "the profile of files
that declare none" and `:1135-1139` parses it for `fpr describe`,
but `compiler/Frontend/ProjectProfile.hs:88-92` discards the language
(`Right (_, fs)`) and `compiler/Compile.hs:509-524` resolves profile
from file line → `--profile=` flag → `"base"`; the manifest is never
consulted and no `--profile=` is synthesized in project build/check.
So the documented workflow (`docs/2026-09-19-PROFILES.md:54-57`,
`docs/2026-12-19-EXTBASE-AND-FPRPKG.md:21`) fails: an extbase
project whose files omit the line is refused for importing ExtBase
modules while `fpr describe` calls it extbase; a `builtin` project
silently compiles as base. Sub-point: project features *override*
`--profile=base,effects` CLI features
(`compiler/Compiler/Compile/Support.hs:161-162`), contradicting
PROFILES.md:56-57. Fix: thread the manifest language into
`resolveProfile` (or pass `--profile=` from project build/check) and
decide CLI-vs-manifest feature precedence.

### 2. Evaluation order contradicts "left-to-right as written" for records and `|>` — M
The decided rule is source order everywhere, explicitly *not
implemented*: record fields are sorted by name before evaluation
(`{b = f 1, a = g 2}` runs `g` first) and `a |> f` evaluates `f`
before `a` (`docs/2026-11-26-V1-SEMANTICS.md:253-258`;
`compiler/Frontend/Desugar.hs:126`, `:154-160` `sortOn fst fs`).
Tuple/list/interpolation/arguments are source-order, so the two most
pipeline/record constructs are the exceptions; any effectful field
or pipe head reorders observably. *Hypothesis:* native typed
lowering may differ from this erased path — if so it is also a
native-vs-Sol divergence. The fix is the already-decided one:
sequencing lets in desugar plus checking optimizer assumptions.

### 3. Env-var truthiness has at least four incompatible conventions — S–M
In one file: `yes n = env n == Just "1"` (only `1` enables),
`on n = env n /= Just "0"` (anything except `0`, including `=false`,
`=no`, `=`, enables), `enabled n = not (yes ("FPR_NO_"++n))` (only
`FPR_NO_X=1` disables) — `compiler/Compiler/Options.hs:103-105`.
Plus `FPR_NO_RUN_CACHE` where any non-empty value disables,
including `=0`, the opposite of the `FPR_NO_*` convention. Sol adds
more (`SOL_JIT=0` disables, `=false` enables; `SOL_NOTYPES` is
`=="1"` only). Prefixes drift too: `FPR_*`, `FPRC_*`,
`FPR_TYPED_IR_*`, `SOL_*`, bare `CROSS`, `PKGSTORE_URL`.
`FPR_NO_INLINE=false` still disables inlining;
`FPR_SHARED_MAP=true` does nothing; no warning either way. This
poisons bisection and WCET comparisons. Fix: one boolean parser
(`1/true/yes/on`, `0/false/no/off`, warn or error otherwise) applied
in `Compiler.Options` and Sol env reads.

### 4. Unknown-flag handling: compile was fixed, build/run were not — S
`fpr compile` rejects unknown options with did-you-mean
(`compiler/Compile.hs:86-95`; retired spellings get replacement
hints, `compiler/Compiler/CommandLine.hs:66-73`). But `fpr build`'s
planner treats any unrecognised token as the source file and a
second positional as `pRest` (`sol-vm/Build.hs:104-106`):
`fpr build --bogus prog.fpr` tries to build a file named `--bogus`;
`fpr build prog.fpr --bogus` parks `--bogus` in rest (*hypothesis:*
ignored in build mode). `--system=posix`/`--host=unix` are silently
swallowed no-ops (`Build.hs:102-103`). Exit codes for usage errors
vary by subcommand (project 2, Sol 1, wcet 1, SRS 2, pkg 2);
*fpr commit ignoring unknown `--` flags is a hypothesis.* Fix:
reuse the compile pattern per subcommand; the suggestion
infrastructure (`Diagnostic.Suggest.closestOption`) exists.

### 5. Spacing changes `-2^2` — S–M
Tight `-2` is a negative *literal* parsed in `term`
(`compiler/Frontend/Parser.hs:284-300,305`); spaced `- 2` is unary
minus, looser than `^` (`:239-247`). Derived parse: `-2^2 = 4`,
`- 2^2 = -4`. Same family: `f -1` applies `f` to `-1`, `f - 1` is
subtraction or an error by position, `f -x` is not an application
argument while `x * -y` works. V1 semantics still says "there is no
unary minus" (`docs/2026-11-26-V1-SEMANTICS.md:99`). Make tight
literals not bind as a `^` base; documenting spacing as semantic is
the trap option.

### 6. `foldRange`/`range`: same name, three signatures, two endpoint semantics — M, breaking
`std/std.fpr:16-18` `foldRange lo hi f acc` is **inclusive** of hi;
`std/list.fpr:33-37` `List.foldRange f z a b` inclusive, callback
first; `core/builtin.fpr` `Int.foldRange f z lo hi` is **half-open**
`[lo,hi)`, as are `Int.fold` and `Int.forRange`. `List.range a b`
and prelude `fromTo` are inclusive. Moving code between them changes
argument order *and* whether the endpoint runs — an off-by-one that
typechecks, in a stdlib whose selling point is proven bounds.
Rename one family (inclusive → `foldRangeIncl`/`rangeIncl`, or
half-open → `foldUntil`) under the no-alias deprecation policy;
loud header warnings as interim.

### 7. Redundant clauses silent, redundant case arms errors, trailing `_` exempt — S
`checkArms` reports unreachable refutable arms but never a trailing
`_`/variable/record arm (deliberate: actor `receive` catch-all)
(`compiler/Exhaust.hs:70-82`); `checkClauses` checks only
exhaustiveness, no unreachable-clause check (`:129-145`). So
`f True = 1. f True = 2. f _ = 3.` silently keeps the first, the
same shape in `case` is refused, and
`case b of True -> 1 | False -> 2 | _ -> 3` is accepted. Three
redundancy policies for one concept; clause usefulness reuses the
existing Maranget code, and the `_` exemption should be documented
as actor-driven.

### 8. Silent wrong answers in stdlib numeric/error corners — S–M
- `Math.powInt a n` returns `0` for negative `n` and runs on fuel
  64, so huge exponents silently truncate (`std/math.fpr:93-100`),
  while `^`/`Int.pow` error on negative exponent and neighbouring
  `Math.truncate/floor/ceiling/round` return `Option`
  (`std/math.fpr:107-120`). Also `Int.mod` is written as if
  correcting truncation while `/` is already floored — an identity
  (`core/builtin.fpr:58`); there is no `Int.quot` beside
  `I32.quot/rem`, `I64.quot/rem`.
- `FixedMap.insert/insertWith/alter` return `(Option Unit, FixedMap)`
  with `None` = full (`std/fixedmap.fpr:5-18`) — Option as a success
  flag for a failure with a reason, against the stated policy
  (`std/option.fpr:6-8`, `std/result.fpr:5-9`); every other map's
  insert returns just the map.
- Sentinels and Bool-swallowing: `Tcp.port` error → `0`,
  `Encoding.hexVal` → `-1`, `strIndexOf` → `-1` vs
  `String.indexOf` → Option; `File.exists/isFile/isDir : Bool` vs
  `File.info/size : Result` (`std/file.fpr:69-80`); `Log.levelOf`
  maps unknown strings to `Info`; `Json.stringListField` drops
  non-strings. `Tcp.serve*`/`Http.serve*` return a bare `String`
  stop-reason vs Result elsewhere; `Proc.spawn` runs to completion,
  colliding with actor `spawn`.
- Error strings are load-bearing API: `"mailbox full"`,
  `"dead actor"`, `"deadline"` are string-matched by
  `TypedActor.alive`, `Supervisor._reasonOf`, `Http.refusedStatus`,
  so rewording a message can break control flow. Typed error
  variants for actor refusals would close this. (`std/panics.tsv`
  "world" panics owed Result conversion are already tracked —
  deliberate-leave.)

### 9. Three function forms, three parameter grammars — M
Top-level clauses take full atomic patterns
(`compiler/Frontend/Parser.hs:1603-1619`; `f (x :: xs) = …` needs
parens); local functions take names only (`:1675-1685`); `fn` takes
names/`_`/irrefutable tuple/record patterns (`:137-168`) with
*syntactic* irrefutability (`isIrrefutableSPat`, `:810-830`):
`fn (Box x) -> x` is refused even for one-constructor `Box`, while
block-let `Box x = …;` is accepted via the semantic check
(`compiler/Exhaust.hs:108-111`) and a clause parameter accepts it.
No semantic reason for the `fn`/let split.

### 10. Sequencing: four spellings, three discard rules, position-dependent `;` — M
Bare `e;` requires `Unit`; `_ = e;` discards anything including a
`Result` failure; `a >> b` discards anything silently
(`compiler/Infer.hs:699-702`, no constraint on `a`). Bare-statement
legality depends on position: `then` branch uses full `block`,
`else`/case-arm/`fn` body use `bindBlock` (bindings only)
(`compiler/Frontend/Parser.hs:546-580,1627-1662`), so
`if c then print "a"; 1 else print "b"; 2` parses asymmetrically.
*Hypothesis (parser-derived):* a pipe-operand lambda body is plain
`expr`, so `x |> fn y -> z = y; z` cannot bind where
`f (fn y -> z = y; z)` can.

### 11. Builtin silently skips safety and view-purity checks — hypothesis, S to document / M to change
`compiler/Compile.hs:1018` — `oBuiltin` bypasses `checkSafetyPhase`
entirely (only `measureCheck` runs), same as `--no-safety`;
`Compile.hs:299` skips `checkViewPurity` for builtin. The
safe/unsafe taint discipline Base/ExtBase enforce does not apply to
the profile where mistakes are hardest to debug, and `unsafe`
markers become decorative. *Hypothesis:* no equivalent check runs
elsewhere (no other caller of the safety phase found); if the
reason is "Builtin has no actors and the checker is actor-shaped",
it is recorded nowhere. Owner decision: document as deliberate, or
run the non-actor parts.

### 12. Trap vs refuse vs runtime-check: two undocumented exceptions — S–M
The deliberate core: Builtin is `ProvedOnly`, Base/ExtBase/Sol get
runtime checks (`compiler/Compile.hs:919`,
`compiler/Precond.hs:743-745,781-784`); unproved division refused
in Builtin, traps elsewhere. But: (A) an unproved *index* in
Builtin still gets a runtime trap (`Precond.hs:1798,1821` —
`IndexTrap` not in the refusal set), decided 25 Dec because 139
open indexes in prelude/std would otherwise stop those modules
compiling (`docs/2026-12-25-INDEXING-DECISION.md`,
`std/open-indexes.tsv`), so "Builtin has no run-time check" (the
refusal message, `Precond.hs:801`) is not yet true; (B) fixed-width
`I32/I64.shl/shrU/shr` with unproved count are refused in *every*
profile (`Precond.hs:822-829`) while `setBit/clearBit/testBit` and
`quot/rem/mod/divU` trap at runtime in Base+. Same family, two
failure modes, no user-facing doc states which. Document the
taxonomy (obligation × profile → proved/refused/runtime-check/
trap); finish the index refusal or bless the exception.

### 13. Pipe-order exceptions that silently do the wrong thing — S, breaking
Against "data comes last everywhere in std" (`std/option.fpr:8`):
`Result.check : Bool -> e -> Result Unit e`
(`std/result.fpr:72-74`) puts the condition first, so
`cond |> Result.check "why"` pipes the condition in as the error.
`Order.by key cmp` vs `List.sortBy cmp key xs` /
`Vector.sortBy cmp key v` flips comparator/key order between
combinator and consumers. Deadline position flips:
`Actor.callUntil deadline me a q` vs
`TypedActor.takeUntil self deadline` (Within=duration /
Until=absolute naming itself is good). Binary data-last ops
(`List.append xs ys`, `Map.union a b` first-wins,
`Option.orElse other primary`, `Order.thenBy second first`) read
backwards in direct calls — deliberate pipe-first design, document
the reading. IO is subject-first (`File.writeText path text`) but
`Stream.write bytes s` and `File.seek at s` are subject-last.
Bare prelude helpers reverse std order and step-function argument
order (`listDrop l n`, `listFold f z l` step `(a -> b -> b)` vs
`List.fold` step `(b -> a -> b)`) — public names, so at minimum
document as legacy.

### 14. Compiler-internal helpers are public std API — M
Fusion targets are exported from `std/list.fpr` (`foldRange`,
`mapRange`, `mapRangeForward`, `buildRange`, `lengthRange`,
`mapFilter`, …) and `mapRange` calls its callback **descending**
b→a while `mapRangeForward` ascends (`std/list.fpr:44-55`) — the
name does not warn. Same pattern: `String.linesGo/wordsGo` public
with fuel argument vs private `_splitGo`, `Result.collectGo`,
`Semver.numbers/listCompare`, `Http.controls/token/refusedStatus`,
`Clock.two`, merged-module residue (`cache*`, `durable*`, `conn*`,
`owned*`, `resolver*`…). The underscore=private convention exists;
apply it, or move fusion targets to a clearly-internal module.
Pre-1.0 is when this is cheap.

### 15. Indexing/slicing API shapes vary by container — M (pre-1.0)
Trap-on-miss: `xs ! i`, `String.at s i` (container first),
`Vector.get i v` (index first) — `compiler/Precond.hs:1806-1812`
special-cases each order. Option-on-miss: `List.get i xs`,
`String.get i s`, `std/vector` `get i v`. Result-on-miss:
`Bytes.at i b`, `Bytes.slice start count b`
(`core/builtin.fpr:374-382`). Clamp-silently: `String.sub`,
`String.slice from to s`, `List.take/drop`. Three failure policies
and two argument orders for "read element / read range";
`String.at` is the odd order out. The trap itself is decided and
consistent; the API shapes aren't.

### 16. Map family naming and exposed internals — S–M, breaking
Four map types (persistent `Map`, `SortedMap`, linear `Map 1`,
`FixedMap`). `Map.update` is an exact alias of `Map.alter` (also
`Map.Lin.update`, `SortedMap.update` — "alter under its older
name"). `Map.toMap cmp m` returns a **SortedMap**;
`Map.Lin.freeze`/`FixedMap.freeze` also return SortedMap,
`FixedMap.toMapLin : Map 1`, `Map.Lin.thaw : SortedMap -> Map 1`.
Constructors exposed (`Map.Tree/Ops/Map`, `SortedMap.Tree/…`);
`std/json` reaches into SortedMap internals. `Map.strings`/
`SortedMap.strings` are values, `Map.Lin.strings Unit` and
`FixedMap.strings n` are functions. Rename `toMap` →
`toSortedMap`, drop `update` aliases.

### 17. CLI surface: flag styles, help completeness, dual-mode build — M
Flag values: compile is `--flag=value` only (exceptions
`--trace-fn NAME`, bare `--callables` = summary); build is
space-style (`-o out`, `--harts N`) but `--manifest=FILE`,
`--target=…`; Sol accepts both for `--allow`/`--redo`, `=`-only
elsewhere; SRS space-style; wcet/pkg `=`-only. Short flags scarce
and inconsistent (`-h` exists for sol/pkg/wcet, not top level).
`fpr help`/`--help`/`version` ignore extra args; no-args exits 1
with usage on stderr, `fpr pkg` no-args exits 0 on stdout;
`fpr test` with no tests exits 0; *`fpr describe` exiting 0 despite
diagnostics is a hypothesis.* Build/run are dual-personality
(project mode iff no positional file), so flag sets and defaults
depend on cwd manifest; `--release` is accepted in file mode where
it is meaningless. Help omits many accepted flags (`--cost`,
`--callables`, `--editor-json`, budgets, `--foreign`, `--export`,
`--no-safety`…) that `compileOptions` knows
(`compiler/Compiler/CommandLine.hs:81-93`);
`fpr compile --target=bytecode` routes to Sol `--asm`
(`compiler/Main.hs:117-119`) but is absent from `compileOptions`,
so no did-you-mean. Cheapest slices: accept both `--flag value` and
`--flag=value` everywhere, top-level `-h`, help generated from the
same lists the parsers validate against.

## Clarify in docs — decided behaviour, uncollected

### 18. The profile reference doc describes a system that no longer exists — S
`docs/2026-09-19-PROFILES.md:3` claims "reference for what ships
today", but: effects/capabilities are no longer default in Sol
(`compiler/Frontend/Normalize.hs:63-69`, reversed 8 Dec) though
PROFILES.md:48-68 says they are; `--arc` is refused
(`compiler/Compiler/Compile/Target.hs:60-61`) though
PROFILES.md:31 presents it, and the same line lists removed
`Word.*`; `--host=esp-idf` and its `machine/esp-idf/` +
`platform/esp-idf/` trees are gone (README.md:156-157) though
roughly a third of PROFILES.md covers it; legacy spellings
"still work" per PROFILES.md:88-92 but are retired-and-refused in
code (`CommandLine.hs:65-73`); the matrix omits target refusals
users hit first (posix requires 64-bit, builtin RV32 raw/heap
requires RV64 except `--raw-word-v1`, `--lib`/`--export` need
builtin+raw or heap-budget). This is the doc README.md:122 and
`fpr --help` (`compiler/Main.hs:74`) point at, and it never mentions
the trap-vs-refuse contract (item 12), the single most
behaviour-changing profile difference. One editing pass: archive
esp-idf, correct effects/arc/spellings, add refusals + taxonomy.

### 19. Semantics docs disagree with code and each other — S
`docs/SEMANTICS.md` banners itself the alpha-2 contract "kept as
written", yet PROFILES.md:3-4 and `docs/2026-09-18-BASE.md:3` cite
it as carrying the contract. Inside it contradicts itself: string
indexing "one-based" (:74) vs "zero-based byte offsets" (:111,
correct); `Int` "overflow wraps silently" (:102-104) vs exact
bignum promotion since 0.15.0; `&&`/`||` operators, equality
giving up at depth 64, `QOS_ABI_VERSION 12`/`codegenRev 8` (:431)
vs `codegenRev = 326` (`compiler/Codegen.hs:64`). All three docs
cite Python conformance suites that no longer exist
(`tests/check_base.py` README.md:140, `tests/check_profiles.py`
PROFILES.md:199, `tests/check_std.py` STD.md:6,199, ~20 more
slots; no `.py` under `tests/`/`tools/`). BASE.md references a
`hal/` directory and `compiler/Build.hs` (now `sol-vm/Build.hs`),
neither of which exists. `docs/2026-11-26-V1-SEMANTICS.md` is the
living register but has stale clauses (no unary minus :99, literal
range, String `<=` refused since allowed, float-in-structure `==`
as crash since refused, refutable block-let since implemented).
`SKILL.md:58-59` says a literal above 4611686018427387903 "does not
parse" — false since exact-Int literals
(`compiler/Frontend/Lexer.hs:164-165`), and SKILL.md frames itself
against 0.19.0-dev/0.18.0, six releases stale. Retire or refresh;
point PROFILES/BASE at the v1 pages.

### 20. Std layer truth is one TSV; headers and docs disagree three ways — S
10 std modules carry an "(ExtBase)" header but are gated lower
(`task`, `http`, `ws`, `log`, `config`, `encoding`, `journal`,
`kvlog`, `store` are base, `decode` is builtin in
`std/layers.tsv`), so users add `profile extbase.` unnecessarily —
which widens their ceiling silently. Layer-gate doc counts are
stale: 77 modules claimed (`docs/2026-12-09-STD-LAYER-GATE.md:22`),
actual 99 rows (Core 4, Builtin 30, Base 42, ExtBase 23).
`docs/2026-09-20-STD.md:50-53` disclaims its headings then presents
builtin `std/mvu`/`std/persistent` under "Base".
`std/map`, `std/vector`, `std/binary`, `std/fixedmap`,
`std/encoding` are Base solely because they need `runtime/vec.c`,
which a builtin image doesn't link — so the pure collections
bare-metal programs most want are unavailable in Builtin while
`std/mvu`, `std/json`, `std/sortedmap` are Builtin; the reason
lives only in TSV comments. Fix headers (a sol-check could enforce
header==row), drop or regenerate counts, list vec exclusions in
PROFILES.md. Related: `profileCeiling` maps everything
non-builtin/base to extbase (`compiler/Layers.hs:57-61`), so the
`app` layer can never be imported and PROFILES.md:75 "extbase and
sol reach everything" is false for `app` rows; a layered root
compiles at its own layer (`Layers.hs:197-199`), so `fpr check` on
a file passes where importing it refuses; `FPR_LAYER_GATE=off`
silently disables the gate (`compiler/Compile.hs:617-619`).
ExtBase differs from Base *only* in layer ceiling — defensible,
but combined with the headers users can't predict what
`profile extbase.` buys.

### 21. Actor verbs: four layers, collisions — glossary S; renames forced
Builtins `spawn/send/receive/myself/kill/yield/ask/serve`; prelude
`Actor` struct `send/recv/recvRes/self/spawn/yield`; `std/actor`
`spawnWith/sendRetry/sendSure/call/callWithin/callUntil/reply/
answers/answersTo…`; `std/typedactor` renames all again because a
module may not name a function after a builtin (translation table
`std/typedactor.fpr:24-35`: spawn→start, send→tell, receive→take,
myself→current, kill→stop, yield→pause, ask→callSure).
Collisions: `Actor.call` vs `TypedActor.call` vs prelude `ask`
(panicking callSure); `TypedActor.stop` = kill vs `Supervisor.stop`
= Result call with timeout vs `Tcp.stop` = close listener; `start`
= spawn vs supervisor start vs `Task.start`. Deprecated
`sendAwait/awaitFrom/…` remain public. The renames are forced;
what's missing is one glossary cross-linked from all four layers,
plus dropping deprecated aliases if QOS wires no longer need them
(*hypothesis*).

### 22. Terminology: three targets, three manifests, two profiles — S–M
Compile `--target=rv32|rv64|a64|…|bytecode`; build
`--target=linux-aarch64|…|qos-portable` (`sol-vm/Build.hs:98-101`);
manifest `[target] name = "host"|linux-*|…`. `fpr describe` reports
`system: sol|posix` but `sol` is not a `--system` value. Profile
spellings: file `profile base.`, CLI `--profile=base,effects`,
manifest `profile = "sol, effects"`, describe identity
`fpr-profile:v1:base:effects`; `capabilities` silently dropped
without `effects`. "Manifest" means project `fpr.toml`, compile
`--manifest=FILE` (text, implies `--cost`), and
`fpr wcet --target-manifest=M.json` (JSON). Cost vocabulary:
`--cost`, `@f.cost`, `fpr stdcheck` vs `--stdcheck` vs
`make stdcheck`, `fpr check` vs `fpr sol --check` vs
`--check-only`, `fpr doctor` vs `fpr cache doctor`, JSON to stdout
(`describe --json`), file (`wcet --json=FILE`), or stderr
(`--callables=json`). And "profile" also names codegen policy
(`HostedBase/QosApp/Rv32/Builtin/BuiltinArc`,
`compiler/Codegen/Policy.hs:16-24`) — mapping is system-driven, so
a `base` program is `HostedBase` on posix, `QosApp` on
qos-portable; `--raw` yields `BuiltinArc` though `--arc` is
refused as removed; `oBase` means "posix system", not base profile
(`compiler/Compiler/CommandLine.hs:16`); cache tags still say
`-arc`; `validatePolicy`'s Rv32 message blames "builtin ownership
policy" for the non-builtin rv32 hosted policy
(`Policy.hs:78`). Rename one "manifest" (`--cost-manifest=`),
fix describe's `system: sol`, terminology table for the rest.

### 23. Operators and equality: type-directed, defaulting, representation-exposing — S docs / M code
`+`/`-` mean arithmetic, concatenation, and *deconcatenation*
(suffix removal, silently unchanged if not a suffix) for
String/List (`compiler/Infer/Operators.hs:576-585`); `*` fires for
Mat4/Vec4 record *shapes* (`compiler/Infer.hs:730-745`); user
operators only via uniquely-named `<Struct>.<op>`. Unconstrained
numeric sites default to `Int` (`Operators.hs:537-545`), so
`fn x -> x + 1` is Int-only while `==` stays polymorphic.
`%`/`^` availability varies: F32 neither, F64 `^` not `%`,
I32/I64 `%` not `^`. `(+)` is a name only in
definition/signature/struct-field position — no expression form to
pass `Int.+` as a value, so `List.fold (+) 0 xs` needs a lambda.
`==` is structural for data, identity for functions/actors/Vectors,
IEEE for bare floats — but refused for a float inside
tuple/list/record while allowed for a float field a nominal `Type`
declares (`Operators.hs:450-475`): `{a = 1.5} == {a = 1.5}` refused,
`P 1.5 == P 1.5` fine, named `Record {a : F64}` behaves like the
anonymous record. `SortedMap` `==` compares AVL shape (documented,
`std/sortedmap.fpr:17-20`; `SortedMap.equal` is the real test)
while `Map` is canonical. Function `==` is identity (V1 semantics
marks **[decide]**). One operator, four semantics, chosen by type
shape.

### 24. Reserved words are contextual and profile-dependent — S docs
Reserved: only `fn case of if then else Type Sig Struct use`
(`compiler/Frontend/Lexer.hs:102-103`). But `and or unsafe measure
profile Record Refine Layout CoType Effect pure trusted when as in
delay force` are syntax in some positions, names in others. Effect
words (`get perform forward exit with handle stage`) are syntax
only with the effects feature — always on in Sol, opt-in natively —
so the same file can mean different things as `.sol` vs `.fpr`, and
defining `get` breaks when the feature switches on. `use` is
definable in signature position but not as a definition.
Identifiers accept Unicode letters but signature/use-alias/
effect-variable positions are ASCII-only; `_1` is a value name,
`__x` and `1_000` refused. None of this is in one consultable
place. Related tiers: builtin primitives cannot be redefined,
`require` cannot be defined (`compiler/Precond.hs:1451`),
`toString` only warns, prelude-name clash errors in Sol but
shadowing is silent natively, `_go`-style privacy is convention
only (`M._go` works), first-letter case enforced but module
aliases may be either case.

### 25. Refine/preconditions/measures: one slot, narrow fragment, spelling-dependent proof — S
A parameter predicate slot carries precondition, `measure`, or both
joined by `and` (`compiler/Precond.hs:584-600`). The grammar is a
decidable fragment: comparisons over `+ - *`, `and/or`, `len` of
List/String only — no `not`, no `%`/`/`, no field access, no `len`
of Vector/Bytes (`:602-660`). `Refine` works only as a whole
parameter/result/constructor-field type (`List Pos`, refined record
fields, `Pos.check/must` refused/missing — decided for 1.0).
*Hypotheses (found 26 Dec, unverified at 5aecbfb):* a direct
`""`/`[]` argument to a `Refine (s : String | len s > 0)` parameter
gets a runtime check instead of static decision, while the same
literal bound to a name is decided statically; a postcondition fact
is lost through an unbound nested constructor call.
Spelling-dependent proof is what users can't predict.

### 26. Linearity exceptions, tuple/record gaps, guard asymmetries — S docs
Exactly-once per path, but: paths ending in `error` owe nothing;
`main`/unnamed statements drop linear results; a top-level constant
holding a linear value is *fresh at each reference* (`free g +
free g` is two boxes); right side of `and/or` may not consume an
outer linear; `==`/`print`/`drop`/`send` refuse linear values
rather than consuming; `Vector a` vs `Vector 1 a`, `Map` vs
`Map 1`, with `1` in different positions in type vs declaration.
Syntax gaps: no unit literal (`Unit` is a constructor; `()` prints
but doesn't parse as a value), no 1-tuple, no trailing commas, no
empty record literal (*hypothesis:* `{}` unconstructible), record
patterns bind by name only (no renaming/nesting/literals), no
negative or float literal patterns (float deliberate), braces mean
nine things by position. Guards: clause/local `| cond, pat <- e`
pattern guards vs case-arm `when cond` only; unparenthesised nested
`case` captures following arms, caught only indirectly; clause
groups merge across intervening definitions at top level but only
consecutively locally. Each defensible; together a second language.
One "irregularities" page would pay for itself.

### 27. `unsafe` and effect contracts overload one word each — leave semantics, S docs
`unsafe` means recursion-not-proved-bounded in a signature,
blanket-unsafe in `unsafe program./module.`, blanket-plus-profile
in `unsafe base.` — and says nothing about memory (`Mem.*`/`Addr.*`
carry no marker). It cascades to callers except
`main`/prelude/trusted libraries, so the same call is fine or
refused by where the callee lives. Effect contracts sit in
signatures while types carry no effect; `delay`/`force` look like
functions but aren't values.

### 28. Sol vs native "one grammar, two surfaces" leaks — S docs
Effects syntax always on in Sol, gated natively; `>`/`>!`
statements Sol-only; prelude names differ (`String.slice`,
`List.range` are Sol's; native wants `std/string`/`std/list`);
defining a prelude name errors in Sol, shadowing silent natively;
Sol mailboxes unbounded vs native rings. Sol preamble surface
diverges further: bare panic twins (`ls/stat/exists/sh/parseInt`)
over `Try.*` Result versions — against the std no-panic-twin
policy, deliberate scripting convenience but unstated as such;
`List.find` returns 0/1-element List in Sol vs Option in std;
`List.len` vs `List.length`; `groupby` lowercase. The portable
subset isn't stated anywhere as a checklist.

### 29. Bytes/String name collisions and duplicated mechanisms — S docs, alias rename code
`String` is bytes; prelude `Bytes` is a wrapper over String
(`core/builtin.fpr:349-355`); `std/binary` holds both String-based
readers and the former `std/bytes` linear buffer, which
`std/encoding.fpr:12` aliases as `Bytes` — so `Bytes.pack/new/free`
(buffer) and `Bytes.empty/concat` (prelude type) are different APIs
under one name by import; Sol adds linear `BStr` with no native
counterpart. `Vector.get` in std (Option) shadows builtin panicking
`Vector.get`. Concurrency layers (builtin → `std/actor` →
`std/typedactor` → `std/task` → `parMapList` sequential-in-builtin/
parallel-in-base under one name → `std/job`) are each justified
with no "which one" map; `ask` (dies) vs `callSure` (Result) is
the twin the error policy removed elsewhere. `sol/lib/http.sol`
etc. duplicate `std/http` with different APIs (*hypothesis:*
import resolution decides by profile). FFI paths (`--foreign`,
`--lib/--export`, `--raw-word-v1`, `--plugin`, `fpr build
--module`, `--embed`, `--with driver.c`, `machineInterrupt`) are
documented in four places with no decision table. Build entry
points (Makefile variants each duplicating cabal + raw-ghc
fallback, four cabal.project files) vs README's "build scripts
only in Sol" rule that doesn't mention the Makefile exception.

### 30. Stale header examples and small naming drift — S
Header examples are the primary documentation and some don't run:
`std/file.fpr:119-123` shows `use "std/dir"` and
`Path.hasExtension` (neither exists); `std/log.fpr` shows
`use "std/logfile"`; `std/binary.fpr` shows `use "std/bytes"`;
`std/os.fpr` header lists merged-away modules. `File.remove`
defined twice identically (*hypothesis:* second unreachable);
`File.create` creates a *directory*, `File.createText` a file;
`File.readBytes` returns `String`, not `Bytes` (documented
intentional). Small drift: defaulting names (`withDefault` vs
`getOr` vs `envOr`/`optionOr`/`stringOr`), size names
(`length` vs `len` vs `size`), `Int.abs/min/max/mod/pow` vs
`Math.*` duplicates, `Math.absF` F-suffix vs `F64.ofInt`,
`Store.put` vs `KvLog.tryPut` with same `Format` type and different
`openWith` order, Json vs Decode vs Wire constructor vocabularies,
concatenated lowercase module names (`sortedmap`, `typedactor`)
beside abbreviations (`ws`, `ui`, `mvu`), `std/std.fpr` module
named std containing a `Std` struct duplicating Math/List, time
units in comments only (µs vs s vs ms vs ticks), two std CLI
parsers (`std/cli` honours `--`; `std/config`'s `Config.positional`
skips all `--*` including after `--` — small solve-code), cache
dirs `~/.local/state/sol` vs `~/.sol/cache` (not `~/.cache/sol`).

### 31. Versioning duplication — S
The cabal lag is deliberate and documented (cabal `0.24.0`,
CLI `0.25.0-dev` on main, RELEASE.md:5-8) — not an inconsistency.
But the version string is hard-coded in three places
(`compiler/Main.hs:49`, `sol-vm/Sol/Main.hs:127`,
`sol-vm/Sol/Main/Repl.hs:77`) and the comment at `Main.hs:45`
("keep in step with fp-risc.cabal") is now false by design,
inviting a future editor to "fix" it back; 0.13.1 printing
`Sol 0.14.0-dev` (README.md:111-113) shows it has bitten before.
LSP `lsp/package.json:6` is 0.9.9, notes top out at 0.9.8, install
example installs `fpr-lang-0.9.2.vsix`. Package versions two-part
`v1.0`, toolchain pins three-part semver, hash spellings vary
(`name.vX.Y#hash`, `use "name#hash"`, `"vX.Y#b3:HASH"`,
`.fpr/store/b3-<hash>.fpr`), `fpr.lock` vs `fpr-pkg.lock`. One
shared version constant (or a match check), fix the comment,
refresh LSP/SKILL.

### 32. Numeric caps vary by entry point — S docs
`Int` exact in all profiles, but literals/`parseInt` cap near
2^62 (`core/builtin.fpr:95-100` wire parser bound) while exact-Int
literals are any-size; three integer parsers disagree
(`parseInt`/`String.parse` panics + whitespace-tolerant +
arbitrary precision; `String.toInt` Result + whole-string;
`_wireInt` Result + 63-bit cap; `Parse.int` accepts leading `+`,
`String.toInt` doesn't). `F64.toInt : Option` exact-total vs
`F64.ofInt` lossy-total vs `I32.ofInt : Option` vs `I32.truncN`
wrapping; I32 has `toF32`, I64 has no F32 conversion; bit ops
`band/bor/bxor` beside shouting `BITSET/BITSHIFTL/…` and
`I32.and/or/not` beside `and/or` operators; literal suffixes
`1.5`/`1e3`/`2d` F64, `2f` F32, `1.` is Int-plus-terminator.
Small-Int width 63 vs 31 bits by target, so promotion points
differ rv32 vs rv64 (observable via fuel/WCET, not values). The
core spec's §1.9 gap list is headed "26 Nov 2026" with entries
closed later in-line; readers can't tell which gaps remain.

## Deliberate — leave, at most state the rule once

- Builtin index-trap exception (item 12A): decided 25 Dec,
  principled; state it wherever the Builtin contract is stated.
- `String` is bytes, no character type, rendering not
  round-trippable (`[a, b]` ambiguous, `F64` 2.0 prints `2`):
  decided for 1.0, deferred to 2.0; cost is newcomer assumption.
- WCET exit codes 0/3/4, SRS 1/2/3: documented, distinct outcomes.
- Data-last binary ops and HAL subject-first IO: pipe/seam design;
  document the reading and the IO exception.
- Typedactor renames: forced by the builtin-name rule; glossary.
- Retired-spelling refusals with replacements: the model the rest
  of the CLI should follow.
- Cabal 0.24.0 vs CLI 0.25.0-dev: documented in RELEASE.md.
- ExtBase = Base + layer ceiling; `app` layer unreachable;
  `parMapList` sequential in builtin (documented at both sites).
- README/RELEASE/docs-index links and example files checked clean;
  profile/system matrix refusals enforced as documented; layer
  gate enforcement matches its doc.

## Done so far

**Step 1 of the order below, 30 December 2026** (items 1, 3, 4 and the
`Math.powInt` part of 8).

- **1, project profile.** `Frontend.ProjectProfile.projectProfile` gives
  both halves of the manifest's profile, and `resolveProfile` uses the
  language for a file that has no profile line. `--profile=` may repeat
  the project's language and is refused when it names another. Features
  from the command line now come before the manifest's; the grammar reads
  only `effects` from that list, so the two orders parse alike today.
  Checked by five rows in `tests/sol-checks/layer-gate.sol` over
  `tests/layer-gate/project-extbase` and `project-base`.
- **3, switches.** `Compiler.Switch` is the one reader: `1`, `true`, `yes`,
  `on` or `0`, `false`, `no`, `off`, in any letter case; empty is unset;
  any other value is refused with the variable's name. All 67 switches of
  `Compiler.Options` and 41 direct reads in the compiler and the Sol VM go
  through it. `FPR_NO_RUN_CACHE=0` now keeps the run cache.
  Not moved: settings that take a word or a number (`FPR_LAYER_GATE`,
  `SOL_INCREMENTAL`, `SOL_METAL_MAP`, `SOL_TABLE_CAP` and the like), and
  the prefixes, which are item 22's.
- **4, options.** `fpr build` and `fpr run` name an option they do not take
  and offer the one near spelling. A second program after the first is
  named too. What follows the program in `fpr run` still goes to the
  program. The audit's reading was off in one place: the unknown option
  was refused before, with the bare usage text, and not built as a file.
  `--system=posix` and `--host=unix` stay: they name the only values.
  Exit codes per subcommand are not unified.
- **8, `Math.powInt`.** It has the precondition `n >= 0`, as `^`: a
  negative exponent is refused at compile time or faults at run time. Its
  fuel is the exponent itself in place of a fixed 64, so it cannot stop
  early. (Written as `a ^ n` it left the fragment `fpr stdcheck` checks.) Cases `tests/conformance/std-math-powint*`. The rest of item 8
  (`FixedMap`, sentinels, error strings) is open.

**Step 2 of the order below, 30 December 2026** (items 2, 5, 7).

- **2, evaluation order.** Record fields run as written, in a literal and
  in an update after the base, and `a |> f` runs `a` first. Three places
  changed. The precondition pass (`Precond.goE`) rebuilt `x |> f a` as
  `f a x` before either desugarer saw it, which is where the pipe order was
  lost on both sides; it now binds `x` first when both sides still run
  something (`runsNothing`, by the arity of the definition). The typed
  desugarer (`Frontend.Desugar.Typed`, native) and the untyped one
  (`Frontend.Desugar`, Sol) bind record fields in written order when that
  differs from the order of the names, and bind a pipe the same way where
  one reaches them. The audit's guess that native and Sol differed was
  wrong: both had the old order. Cases `eval-order-record`,
  `eval-order-pipe`.
- **5, `-2^2`.** A bare negative literal as the base of `^` reads as the
  spaced form: `-2^2` is `-4`, with or without spaces. `(-2)^2` is 4. Other
  uses of a tight literal (`f -1`, `x * -2`) are unchanged, and so is the
  rest of the family the item lists (`f -x`). Case `int-neg-literal-power`.
- **7, redundant clauses.** `Exhaust.checkClauses` refuses a clause that
  the unguarded clauses before it cover, with its number and the covered
  call. One rule now holds for clauses and arms, including the exemption
  for a last arm of names and `_`, whose reason (actor `receive`) is in the
  semantics. The message points at the function's line, not the clause's.
  Cases `clause-unreachable`, `clause-unreachable-guarded`.

**Step 3 of the order below, 30 December 2026** (items 18, 12, 19, 20, 30:
the docs pass).

- **18, PROFILES.md.** Rewritten against the compiler. Gone: the esp-idf
  host (a third of the page), `--arc`, `Word.*`, "the 1.x spellings still
  work", Sol having effects by default. Added: the order in which a file's
  profile is found (item 1), the target and ABI refusals with their words,
  the retired spellings. Each profile-against-system refusal was run by
  hand; no check holds their words yet.
- **12, the taxonomy.** PROFILES.md has the table: obligation by profile,
  giving no code, refused, a check or a trap. The two exceptions are stated
  as exceptions: an index in Builtin is still tested at run time, and a
  fixed-width shift count is refused in every profile. Documented only:
  finishing the index refusal (12A) is step 5's, an owner decision.
- **19, the semantics pages.** `SEMANTICS.md` is retired by a banner that
  lists what in it is false today; the text is kept as the alpha 2 record,
  not moved, because many pages link to it. BASE.md and PROFILES.md point
  at the v1 pages. In the v1 register one clause was stale: a refutable
  block pattern is refused (it said "not yet implemented"), and it left
  the list of traps. The audit's other stale clauses there had been fixed
  already. `SKILL.md`: the literal claim and the version paragraph are
  corrected; the rest of it was not checked again, and it says so.
  The 700-odd `check_*.py` names in dated design notes are left: those
  pages are records of their day.
- **20, layers.** Eleven headers said ExtBase over a Base or Builtin row
  (the audit's ten and `std/json`); they now name the row's layer, and
  `tests/sol-checks/std-layers.sol` refuses a header that names another.
  Most headers name no layer, which the check allows. The gate doc's
  counts are corrected and dated. PROFILES.md lists the collections that
  are Base because of `runtime/vec.c`, says no profile reaches `app`, that
  a layered root compiles at its own layer, and that `FPR_LAYER_GATE=off`
  is silent. Not changed: those three behaviours themselves.
- **30, header examples.** `std/file`, `std/log`, `std/binary` and
  `std/os` no longer show imports of modules that were merged away.
  `File.remove` was defined twice with the same body; one is left. The
  naming drift the item lists is step 4's and step 6's.

**Step 4 of the order below, 30 December 2026** (items 6, 13, 16, 14 and
the `FixedMap` part of 8: the breaking renames). No alias is left for any
of them; an old name that is unbound says what to write
(`tests/sol-checks/std-deprecations.sol`, fixture `renames-old.fpr`).

- **6, range folds.** The audit counted three signatures; there are four
  `foldRange`s, and three of them (`List`, `Effect`, `Std`) include the
  upper end, as `List.range` and `fromTo` do. The one that did not was the
  prelude's, which no program here or in the sibling repositories called.
  So it is the one renamed: `Int.foldRange` is `Int.foldUntil` and
  `Int.forRange` is `Int.forUntil`, natively and in Sol. "Range" now
  includes its end everywhere. The three inclusive folds still differ in
  argument order (`Std.foldRange lo hi f acc` against `f z a b`); not
  changed.
- **13, pipe order.** `Result.check why cond` takes the condition last, so
  `cond |> Result.check "why"` works. `Order.by cmp key` takes the
  comparator first, as `List.sortBy` and `Vector.sortBy` do. Both swaps are
  type errors at an old call, not silent. The rest of the item (deadline
  position, `Stream.write`, the bare prelude helpers) is documentation and
  is step 6's.
- **16, maps.** `Map.toMap` is `Map.toSortedMap`. `Map.update`,
  `Map.Lin.update` and `SortedMap.update` are gone: write `alter`. The
  owned-map-fold pass no longer names `update`. Constructors and
  `strings` as value or function are unchanged.
- **8, `FixedMap`.** `insert`, `insertWith` and `alter` answer
  `(Result Unit String, FixedMap k v)`: `Ok Unit`, or `Err "full"`.
- **14, internal helpers.** Underscored: `String._linesGo`, `_wordsGo`,
  `Result._collectGo`, `Clock._two`, and the five fusion targets no source
  should call (`List._mapRangeForward`, `_buildRange`, `_lengthRange`,
  `_mapFilter`, `_filterMapped`), with the fusion pass naming them so.
  Left public because programs call them: `List.foldRange` and
  `List.mapRange` (qos, `std/api`), `Semver.numbers` and `listCompare`
  (fprmeta), `Http.refusedStatus`, `controls` and `token` (`std/live`,
  `std/api`, the printer dashboard). The underscore is a convention: the
  compiler does not refuse `L._rangeGo` from another module. The merged
  modules' residue (`cache*`, `conn*` and the like) is not touched.
- **Sibling repositories.** qos calls `List.mapRange` and `List.foldRange`,
  which stay. Nothing in qos, pos1, qchat, hdl or qrepo calls a renamed
  name, by a search of their sources; none was built against this change.

**Step 5 of the order below, 30 December 2026** (items 11, 23 and part of
12A; the owner chose "B" for each).

- **11, Builtin runs the safety check.** `checkSafetyPhase` and the view
  purity check no longer skip Builtin. Twenty-two Builtin programs (the heap,
  the ESP32 examples, the Tang Nano stress programs, three tests) had 69
  recursive or unsafe-calling functions with no `unsafe` signature; each has
  one now. No Builtin std module had a finding.
- **23, `==` on a function is refused**, natively and in Sol, as the float
  refusal is built: directly, inside a tuple, a record or a list, as a type
  argument, and at the call of a polymorphic definition that uses `==`. It
  does not open a named type. The first build did, and refused `==` on every
  JSON value, because `SortedMap` keeps its ordering function in a field and
  `Json.Value` holds one: 28 checks failed. That gap is recorded in the v1.0
  semantics and held by the case `eq-function-named`; in it the native build
  and Sol disagree (a value compared with itself: True and False), which is
  open. The same work fixed how
  a polymorphic `==` or `str` finds a record field at a call: by label, where
  it counted along the row and could read another field.
- **12A, the index refusal: cost found, refusal not on.** The 25 December
  cost was the checked entries, not the proofs
  (docs/2026-12-25-INDEXING-DECISION.md). The compiler now drops the
  partial-application entries nothing names, which takes the prelude's
  price from +26% to +10.7%. That is still over the budget, so the prelude is
  unchanged, `std/open-indexes.tsv` still has its 124 indexes, and an open
  index in Builtin is still tested at run time.

## Suggested order

1. Silent class: `fpr.toml` profile threading (1), env truthiness
   (3), build unknown-flag validation (4), `Math.powInt` (8).
2. Decided-but-unimplemented semantics: evaluation order (2),
   `-2^2` spacing (5), redundant clauses (7).
3. One docs pass: PROFILES.md rewrite incl. trap/refuse taxonomy
   (18, 12), retire/refresh SEMANTICS.md + SKILL.md (19), std
   headers + layer counts (20, 30).
4. Cheap breaking renames pre-1.0: `foldRange` family (6),
   `Result.check` swap + `sortBy`/`Order.by` (13), `Map.toMap`
   (16), internal-helper visibility (14), FixedMap Result (8).
5. Owner decisions: builtin safety bypass (11), index refusal
   completion (12A), function `==` identity (23).
6. Glossary/terminology: actors (21), targets/manifests/profiles
   (22), one "language irregularities" page (24, 26, 28).
