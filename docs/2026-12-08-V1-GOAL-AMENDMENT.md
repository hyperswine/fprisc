# FP-RISC v1.0 goal amendment (8 December)

8 December 2026. Kind: **spec amendment**. **Decided** by Jack the same day
(ARI-55). Docs only; nothing in the code changes with this page. Read against
fprisc `main` at `bb980031`. The research that posed the questions was read
against `6d6fd1a3`; one commit landed in between
(`bb980031` "Eliminate unsafe annotations across stdlib and Safety checker").

This page amends the living register
([v1.0 core spec](2026-11-19-V1-CORE-SPEC.md)), the draft
[v1.0 semantics](2026-11-26-V1-SEMANTICS.md), and
[What 1.0-rel requires](2026-12-03-V1-RELEASE-CRITERIA.md), which this page
marks **decided**. Where those pages and this one differ, this page wins.
Dated design pages keep their historical text and gain a short status note
pointing here.

## 0. In one paragraph

1.0-rel freezes the meaning of programs that compile, under the 3 December
rule and exit criteria, plus a qualitative use gate: a fresh user, from
signed artifacts and public docs, can install, build a small CLI and script
it in Sol, and a later release keeps a pin's meaning or refuses loudly.
The effects *gate* and `| pure` / `| trusted pure` / `IO` freeze at 1.0;
named effects, mutation classes and capabilities stay experimental, so Sol
opts in like every other profile. Refined results and Shape fields, Shape
and Refine syntax S2, a native `Bytes` type, a BLAKE3 module-identity hash,
and a compile error for refutable `let` bindings must land before the
freeze. Recursion budgets, generated `Pos.check` / `Pos.must`,
and board-falsifiable WCET (including Sol bytecode) follow in 1.x or 2.0 as
named below. (Typed actors were also moved to 1.x here; on 9 December they
were confirmed for 1.0 instead, see §1.4.) `String` in 1.0 is bytes; the UTF-8-valid `String` guarantee
(D10) moves to 2.0.

## 1. Decisions (Jack, 8 December 2026)

### 1.1 Freeze rule and exit criteria

**Accept** the freeze rule and the seven exit criteria in
[release criteria](2026-12-03-V1-RELEASE-CRITERIA.md) §§1–2 as written,
including criterion 4 (CI green on `main`, including `compile-budget`, for
two weeks) and criterion 5 (QOS's `fprisc.lock.json` names the release
commit after a pin trial that passes).

**Also accept** the qualitative use gate and the `fprmeta` path-resolution
intent in
[1.0-rel use and toolchain path intent](2026-12-06-RELEASE-USE-AND-TOOLCHAIN-PATHS-INTENT.md):
a fresh user, given only signed artifacts and public docs, can install the
toolchain, build a small CLI, and automate it with Sol; a later global
release either keeps the pin's meaning or refuses loudly. Path resolution
for `fprmeta` follows that page (operand-based manifest search, no fetch at
launch). `~/.fpr` and `~/.qos` stay the 1.0 locations.

These are now the meaning of "freeze" and the exit criteria of 1.0-rel.
The sentence in core spec §4 that they were "not defined anywhere" is
struck.

### 1.2 Effects, coeffects and capabilities at 1.0

**Freeze** at 1.0-rel only:

- the effects feature gate (`profile LANG, effects.` / `unsafe LANG, effects.`;
  no `profile effects.` shorthand), as already promised by
  [profile gating](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md) §8.5;
- the contract-level purity of the 3 December Q3 amendment
  ([Q3 page](2026-12-03-Q3-PURITY-AND-EFFECTS.md) §7): `| pure`,
  `| trusted pure` (trust-listed modules only) and the built-in effect `IO`.

The **named** effects, handlers, coeffects, mutation-class clauses and
capability surface stays **explicitly experimental** through 1.0-rel. It
is not part of the frozen 1.0 contract. The bit on function types remains
deferred to 2.0 (already decided 3 December).

**Sol must not enable the named surface by default at 1.0.** Sol opts in
the same way as `base`, `extbase` and `builtin`: with `profile sol, effects.`
(or the equivalent project / flag form). This **reverses** the 4 December
decision that "Sol has effects by default"
([gating](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md) §10) and takes the
second horn of
[capabilities](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md) §6.3: the named
surface is experimental, so Sol as a whole is not silently opted in.

**Consequence for existing Sol scripts.** At `bb980031` the compiler still
turns the named surface on for every Sol script. None of the 270 in-tree
`.sol` files writes `profile …, effects.`; they do not need to, under the
4 December default. Changing the default is a breaking change and must land
before 1.0-rel. Every script that uses named effects, coeffects, handlers or
mutation-class clauses will need an opt-in line. Scripts that only use
`| pure`, `| trusted pure` or `IO` will not. A `.sol` file that writes
`profile sol, effects.` already has the same meaning it has today.

### 1.3 Refine growth: results and fields in 1.0; helpers in 1.x

**1.0 must-land:** refined types in results and in Shape fields, with the
usual prove / refuse / one blamed check, as
[`Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md) A10.4 and
[declaration formers](2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md)
§11.1 already decided. A two-sided refined `Int` field is stored raw
(A10.3). The `Shape` / `Refine` declaration syntax, with migration to S2
before the freeze (formers §1), is also 1.0 must-land and is breaking.

**1.x (additive):** generated `Pos.check` / `Pos.must` (formers §11.2),
length and cross-field predicates (§11.3), refined type arguments and
Refine of Refine (§11.4–11.5, already "later, after 0.19").

Release criteria §4, which had parked "refined types in results and fields"
in 1.x, is corrected: A10.4 / §11.1 move to §3; §11.2 and later stay in §4.

### 1.4 Typed actors (Q4)

**Reversed 9 December (Jack):** typed actors are in 1.0. The `Int`-handle API is not what 1.0 freezes; typed `Actor msg` is back on release criteria §3. The rest of this section is the 8 December decision, kept as written.

**Q4 is amended.** 1.0-rel **freezes the current actor API** (`spawn`,
`send`, `receive` and friends on `Int` handles, as the implementation and
semantics §10 describe today). Typed actors are **not** a 1.0 breaking
change. They ship in **1.x** as an **additive typed wrapper** over that
frozen API (`Actor q`, `Self q`, typed replies), not as a replacement that
changes the types of every existing actor program. `Int` handles remain
part of the 1.0 surface, not merely an unsafe escape.

The 19 November one-line Q4 decision ("a typed `Actor msg` handle … and
`Int` handles only as an unsafe escape") is superseded for 1.0 by this
paragraph. The [typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md)
remains the 1.x design; where it would break the frozen `Int` API, the
wrapper rule above wins.

### 1.5 `String` and `Bytes` (D10)

**Native `Bytes`** (arbitrary octets, one meaning on native and Sol) **lands
before the freeze.**

**The UTF-8-valid `String` guarantee (D10 as decided 26 November) moves to
2.0.** 1.0 docs say **a `String` is bytes**: lengths and positions count
bytes, as the implementation already does
([semantics](2026-11-26-V1-SEMANTICS.md) §5 `[is]`). Code-point views may
exist as explicit functions; they do not make `String` validity a 1.0
contract. What `chr` becomes under a UTF-8 `String`, and slices that land
inside a code point, wait with D10 for 2.0.

### 1.6 Trust list and the meaning of "safe"

The compiler trust list (`approvedLibraries` in `compiler/Safety.hs`, 98
paths at this tip: 84 `std/`, 14 `sol/lib/`) **stays** as a **named
transitional policy**, not a proof. A **shrink target must be published**
as part of meeting 1.0-rel (this page does not invent the number). **1.0
requires an explicit `: unsafe` (or `unsafe` on the signature) on every
unsafe function**; there is no hidden unsafety in std. Stale `unsafe`
markers are removed. The 1.0 write-up **names who owns entry and exit**
from the list (this page does not invent the owner).

The existing mechanism stands until that write-up: the list itself,
`tests/check_trust.py` (a std module not on the list is refused), and
[the 15 October allow-list review](archive/2026-10-15-SAFETY-ALLOW-LIST-REVIEW.md)
as the admission record. Qualification alone conveys no trust
(`compiler/Safety.hs`).

The 7 December [style audit](2026-12-07-STYLE-AUDIT.md) is the last
catalogue of volume (including 95 unsafe std functions with no `: unsafe`
signature, under a root check at `95cffe19`). `bb980031` later removed many
`unsafe` prefixes from std signatures; this amendment does not re-audit
that commit. The 1.0 criterion above still has to be met, whatever the
tree looks like at the freeze.

Lexical volume (blanket headers, hand recursion, effects-profile coverage)
is **not** a 1.0 language-freeze gate. Schemes are preferred where a fold
already exists; "zero `unsafe`" is not required.

### 1.7 Recursion budgets

The 26 November [recursion-budgets outline](2026-11-26-RECURSION-BUDGETS.md)
is **1.x additive**. 1.0 keeps today's rule: proved termination (`measure`)
or `unsafe` (semantics §6 `[is]`). The outline's "budget-checked by default
in Base" is not a 1.0 must-land.

### 1.8 Module identity hash

**Before the 1.0-rel freeze**, module identity moves from FNV-1a-64 (16 hex
digits over the compiler's syntax-tree printout, semantics §9) to
**BLAKE3**. This is a **must-land, breaking** change for pins, locks and
`T@hash` identities. Existing FNV-1a-64 pins and store names are not valid
BLAKE3 identities; a documented migration (re-pin, or a converter that
rewrites committed pins and locks) must ship with the change. Freezing
FNV-1a-64 at 1.0-rel is rejected. Package-archive integrity may keep
SHA-256 as it does today
([modules and packages review](2026-12-04-MODULES-PACKAGES-VERSIONING-REVIEW.md));
this decision is about the *module identity* hash.

### 1.9 Shape / Refine syntax and refutable lets

Already decided, and now recorded as release-criteria §3 rows:

- **`Shape` / `Refine` declaration formers, S2 before the freeze**
  (formers §1). Breaking. Not built at this tip.
- **A refutable pattern in a block `let` is a compile error** before the
  freeze ([patterns design](2026-12-02-PATTERNS-AND-ENUMS-DESIGN.md), planned
  for 0.20). Breaking. Slice 1 (or-patterns, contextual `as`-patterns,
  case `when` guards, irrefutable `fn` patterns including `_`) has landed
  (`46c08cbf`). Catch-all lint stays a warning through 1.0. Payload-free
  `Enum.*` / derived `<` stay additive 1.x (the design's 0.19 slot).

### 1.10 WCET

The long-term **reference target** remains cached-SDRAM simple-risc (core
spec, carried-in). **1.0-rel does not claim a bound a board can falsify.**
1.0 ships the resource contracts that exist: `| work`, `| alloc` and
`| live`. Real WCET (a cycle model, IPET, a `mcycle` check, and Sol
bytecode as a WCET target) is **1.x**, cost only. This restates release
criteria §4 and withdraws "always-on type-system WCET" as a 1.0-rel exit
criterion.

### 1.11 Not freeze gates

These are real work, and they are **not** 1.0-rel language-freeze gates:

- FPRLive, Server.qa, and Native Main / Shell.qa / Editor.qa (QOS product
  intent, including
  qos `docs/2026-12-06-NATIVE-MAIN-SHELL-AND-SERVER-INTENT.md`). QOS
  qualification against a release still appears in exit criterion 5 and in
  the use gate.
- Finishing the compiler-pipeline cleanup (core spec §5). December's
  consolidation slices may continue in 1.x; meaning is frozen independently
  of retiring every erased path or kill-switch.

### 1.12 Already deferred, and left deferred

Unless a later owner decision reopens them:

- Q3 option B (effect bits on function types) — 2.0, decided 3 December.
- Refine §11.2–11.5 — 1.x / later, as §1.3.
- Payload-free `Enum.*` / derived `<`; catch-all lint as an error.
- Compiler-gated automatic `map` / `fold` and VList lowering, until Layer 1
  `parMap` is measured. (`List.parMap` and `Vector.parMap` already exist as
  explicit `| trusted pure` functions.)
- Debug instrumentation (`@trace`, stuck detection, a runtime "safe mode")
  — [debugging outline](2026-11-30-DEBUGGING-OUTLINE.md), undecided; release
  builds must keep zero added cost.
- Lean 4 Core formalisation — research-grade; wrappers are not blocked on
  it.
- Additive widths (`Byte` as a *type* is still wanted for `Bytes`; `I8`,
  `I16`, `I128`, `F16` / `BF16` storage), abstract `Sig` members (Q2),
  `Array n a` — already in release criteria §4, except that native `Bytes`
  (and `Byte` if it is required to ship `Bytes`) stays in §3 by §1.5.
- Vector-kernel emission — compiler cost only; no 1.0 meaning change.
- Capabilities C1/C2 (refusing token-free Sol primitives) and mutation
  classes stages 2–3 — part of the experimental named surface, not a 1.0
  freeze item.

Items already on release criteria §3 that this page does **not** slip
remain must-land if they would break a program: `Vec` → `Vector`, HAMT /
`SortedMap` names, fixed-width shift masking and `shr` / `sar` names,
`truncN`, `sendArc` → `sendFrozen` and removal of `Rc.*` / `--arc` /
`FPR_BUILTIN_ARC`, D11's one-alias scheme, the std layer split (Q7),
`print` output (decided 9 December: stable). `intMax` / `intMin` refusal at v1.0
stands.

## 2. What this changes in each document

| Page | Sections | Change |
|---|---|---|
| [Release criteria](2026-12-03-V1-RELEASE-CRITERIA.md) | header, §§1–2, §3, §4, §5 | Marked **decided**. Use gate added as criterion 8. §3 gains Shape/Refine S2, refutable-let error, native `Bytes`, BLAKE3, trust-list policy, Sol opt-in for the named surface; Q4 and D10 rows move or are rewritten. §4 gains typed actors (1.x wrapper), `Pos.check`/`must`, recursion budgets, real WCET; A10.4 leaves §4. §5 records the decisions instead of posing them. |
| [Core spec](2026-11-19-V1-CORE-SPEC.md) | header, carried-in, §1.1, Q3, Q4, Q10, D10, §§2.2, 3, 4 | Amendment listed. Status brought up to 8 December for the stale rows this page names. Q4, D10, Q10, WCET wording and the "exit criteria not defined" sentence amended as above. |
| [Semantics](2026-11-26-V1-SEMANTICS.md) | §§3, 5, 6, 8, 9, 12 | `fn` `_`, case `when`, or- and as-patterns; `String` is bytes in 1.0, UTF-8 deferred; refutable-let becomes a decided 1.0 error (not yet implemented); recursion budgets 1.x; trust list 98 paths and the 1.0 policy; module hash to BLAKE3; §12 checklist updated. |
| [Typed actors](2026-12-02-TYPED-ACTORS-PROPOSAL.md) | header / status | 1.x additive wrapper; not a 1.0 breaking change (reversed 9 Dec: in 1.0). |
| [Int amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md) | header | Note: A10.4 is 1.0 must-land; D10's UTF-8 guarantee is 2.0. |
| [Declaration formers](2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md) | header, §11 | §11.1 is 1.0; §11.2 and later are 1.x; S2 still before the freeze. |
| [Effects profile gating](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md) | header, §10 | 4 December Sol-by-default is reversed for 1.0; named surface opt-in. |
| [Capabilities](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md) | header, §6.3 | Named surface experimental; Sol does not imply the feature at 1.0. |
| [Q3](2026-12-03-Q3-PURITY-AND-EFFECTS.md) | header | Pointer only; contract-level Q3 is unchanged. |
| [Recursion budgets](2026-11-26-RECURSION-BUDGETS.md) | header | 1.x additive, not a 1.0 decision. |
| [Patterns design](2026-12-02-PATTERNS-AND-ENUMS-DESIGN.md) | header | Slice 1 landed; refutable-let error is 1.0 must-land; `Enum.*` is 1.x. |
| [Gap report](2026-11-30-ORIGINAL-FEATURES-GAP-REPORT.md) | header | Status note: `parMap` exists; WCET / Server.qa / Lean claims superseded or deferred as above. The body stays a 30 November assessment. |
| [docs/README.md](README.md) | chronological list | This page is indexed. |

## 3. Contradictions now resolved

| Topic | Older text | Resolution (8 December) |
|---|---|---|
| Freeze / exit criteria | Core spec §4: "not defined anywhere"; release criteria was a proposal | Decided: 3 December §§1–2 as written, plus the 6 December use gate and `fprmeta` path intent |
| Q3 | 19 November: inferred bit on function types; core spec §4 status "not started" | 3 December amendment stands (contract-level for 1.0, bit in 2.0). Status rows catch up. Gate + `| pure` / `| trusted pure` / `IO` freeze; named surface does not |
| Sol effects default | Gating §10 (4 December): Sol has the feature by default; capabilities §6.3 asked stable-in-Sol *or* Sol experimental | Named surface experimental; Sol opts in; 4 December default is reversed before the freeze |
| Refined results / fields | Release criteria §4: 1.x | A10.4 and Refine §11.1 are 1.0 must-land; `Pos.check` / `must` and later growth stay 1.x |
| Shape / Refine syntax | Missing from release criteria §3 | S2 is a §3 must-land row |
| Patterns | Semantics §6: no as-pattern; §3: `fn` refuses `_` | Slice 1 has landed (`46c08cbf`, including conformance `lambda-wildcard`); semantics updated; refutable-let error is §3 must-land |
| Trust list size | Semantics §8: 88 files | 98 paths at this tip; 1.0 policy as §1.6 |
| `parMap` | 30 November gap report: "zero implementations" | `List.parMap` and `Vector.parMap` exist (`| trusted pure`, `(a -> b \| pure)`). Gap report gets a status note; Layer 2 stays deferred |
| Server.qa | 30 November: unwritten LAN IoT dashboard; 6 December qos intent: headless file fixture | Neither is a language freeze gate |
| Q4 | Core spec: typed `Actor msg` in 1.0, "no design page"; release criteria §3 listed it as breaking | Design page exists (2 December). 1.0 freezes the `Int` API; typed wrapper is 1.x additive |
| D10 | Core spec / semantics: `String` is valid UTF-8 in 1.0 | 1.0: `String` is bytes, native `Bytes` must land; UTF-8 `String` is 2.0 |
| Q15 / Int shifts | Core spec §4 (26 November): `Int` shifts "not done" | `Int` shifts were closed 2 December (Int amendment A7/A12); fixed-width masking and `shr`/`sar` names remain §3. Status row updated |
| Conformance | Core spec §4: suite "does not exist"; release criteria: 26 unmapped cases; semantics: stage 0 "does not exist yet" | `tests/conformance/` holds 32 programs (73 files) at this tip. Mapping to clauses is still required (exit criterion 2) |
| Q10 hash | Semantics §9 `[decide]`: freeze the FNV-1a-64 printout at 1.0-rel | Rejected. BLAKE3 before the freeze; migration required |
| Recursion budgets | Semantics §6: decided in outline for Base in 1.0, not implemented | 1.x additive; 1.0 keeps prove-or-`unsafe` |
| WCET | 1 November / core spec carried-in: WCET always exists in the type system | 1.0 ships `| work` / `| alloc` / `| live`; real bounds, including Sol bytecode, are 1.x |

## 4. Status at `bb980031` (for the stale rows this page refreshes)

These figures were read from the tree while writing this page. They are not
a full status pass of core spec §4 or §5.

- **Q3** is amended (3 December) and the contract-level check is in the
  compiler; core spec §4's "effect bit… not started, no design page" is
  stale.
- **`parMap` / `parMapReduce`** are in `std/list.fpr` and `std/vector.fpr`.
- **Patterns Slice 1** has landed; `tests/conformance/lambda-wildcard.fpr`
  shows `fn _`.
- **`Shape` / `Refine` formers** and the refutable-let error are not built.
- **Typed actors** are not built. (8 December: the current API is what 1.0 will freeze; reversed 9 December, typed actors are in 1.0.)
- **Native `Bytes`** is still missing (core spec §1.1 / §4). Sol has a
  builtin `Bytes`; native does not.
- **Module hash** is still FNV-1a-64.
- **`approvedLibraries`** has 98 paths (84 `std/`, 14 `sol/lib/`). The
  "88" comment in `Safety.hs` was removed in `bb980031`.
- **`tests/conformance/`** has 32 `.fpr` programs (73 files in the
  directory).
- **Std layers** are still undeclared. `std/*.fpr` has 83 files (the
  19 November 107-module map in core spec §2.2 remains a historical table).
- **Sol named effects** are still on by default in the compiler (gating
  §10); the 1.0 opt-in change is not built.
- **ARC A1–A5**, `Vec`→`Vector`, and the other remaining §3 renames are
  still outstanding, unchanged by this page.

## 5. What this page does not invent

- A numeric shrink target for `approvedLibraries`, or the name of the
  person who owns entry and exit. Both must be published to meet §1.6.
- A BLAKE3 digest length, encoding, or the exact converter command.
- A re-audit of hidden unsafety after `bb980031`.
- Any change to the remaining undecided `[decide]` clauses (stable `print`, since decided 9 December,
  mailbox contract, store location, and the rest), except those named
  above.
