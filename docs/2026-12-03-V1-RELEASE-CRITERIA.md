# What 1.0-rel requires: the freeze and the exit criteria

3 December 2026. Kind: **decided** (Jack, 8 December 2026,
[v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)). The freeze rule
and the seven exit criteria of §§1–2 are accepted as written that day,
together with the qualitative use gate and `fprmeta` path-resolution intent
of [1.0-rel use and toolchain path intent](2026-12-06-RELEASE-USE-AND-TOOLCHAIN-PATHS-INTENT.md)
(added here as criterion 8). §§3–4 were resorted by the same amendment.
Read originally against fprisc `main` at `46c08cbf`; status dates below say
when a row was last checked.

This page is the meaning of "freeze" and the exit criteria of 1.0-rel.
The living register points here.

## 1. The rule

**1.0-rel freezes the meaning of programs that compile.** After 1.0-rel, a
program that compiles under 1.0 compiles under every 1.x and gives the same
answers, output and exit status (cost may change). So:

- **Before 1.0-rel:** every change that would break an existing program: a
  rename, a removal, a changed signature, a changed answer, a new reserved
  word, a module that moves.
- **After, in 1.x:** additions (a new type, function, module or syntax that
  no existing program could have used) and anything that changes only cost
  (the optimizer, layouts, the runtime's memory scheme).
- **After, in 2.0 only:** a breaking change found after the freeze.

The same rule for std: a module declared Core, Builtin or Base is frozen with
the language; ExtBase and application modules are not (Q7).

## 2. Exit criteria

1.0-rel ships when all of these hold:

1. Every item in §3 is done, or moved to §4 by an owner decision.
2. **Conformance.** Every `[decided]` and `[is]` clause in the spec and the
   semantics page has at least one case in `tests/conformance/`. On 30 December the directory holds 287 top-level
   programs. Individual fixtures name the clauses they exercise. Verifying
   that every required clause has a case remains a release gate.
3. **Sol parity.** Each shared operation has a native/Sol differential case
   (Q6); today `fmath-parity`, `std-shared` and the conformance runs cover
   part of it.
4. **CI green on `main`**, including `compile-budget`, for two weeks.
5. **QOS on the release.** QOS's `fprisc.lock.json` names the release commit
   after a pin trial that passes.
6. **Archives** for macOS ARM64 and Linux x86-64 and ARM64, signed index
   entries, `fprmeta` able to install all three. Path resolution for
   `fprmeta` follows the 6 December intent (operand-based manifest search,
   no fetch at launch). `~/.fpr` and `~/.qos` stay the 1.0 locations.
7. **The pages say what the code does.** The spec's status sections and
   [the `Int` amendment's Part B](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md)
   are brought up to date, and every `[defect]` in the semantics page is fixed
   or decided.
8. **Use gate** (6 December intent, accepted 8 December). A fresh user, given
   only signed artifacts and public docs, can install the toolchain, build a
   small CLI, and automate it with Sol. A later global release either keeps
   the pin's meaning or refuses loudly.

## 3. Must land before 1.0-rel (they break existing programs)

| Item | Decided by | Status (8 Dec, `bb980031`) |
|---|---|---|
| `Vec.*` becomes `Vector.*` | Q18 | **done** (checked 15 Dec, [pre-1.0 audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md)): `builtinEnv` has only `Vector.*`/`Vector.Lin.*`; `Vec.len` is an unbound name |
| HAMT is `Map`, the tree is `SortedMap`; `MutMap`/`HashMap` names go | Q8, Q17 | **done** (checked 15 Dec): `std/map` is the HAMT with `Map 1` and `Map.Lin.*`, `std/sortedmap` is `SortedMap`; no `MutMap`/`HashMap` name is exported |
| Shift names, and fixed-width shift counts as a precondition instead of masking | Q15 | **done** (checked 15 Dec): `shr` is arithmetic and `shrU` logical on `I32`/`I64`; the count is a compile-time builtin precondition `0 <= k < n` (`Precond.builtinPres`), refused when unproved or false |
| Named truncations are `truncN` | Q16 | **done** (checked 15 Dec): `I32.truncN`, `I64.truncN`, and `I32.truncNI64` in place of `I32.ofI64`; `I32.trunc` and `I32.ofI64` are unbound |
| Typed `Actor msg`; `spawn` and `send` stop taking `Int` | Q4 | design page: [typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md) (2 Dec). [T0](2026-12-13-TYPED-ACTORS-T0.md), typed names beside the `Int` ones, and [T1](2026-12-13-TYPED-ACTORS-T1.md), one request shape, landed 13 Dec, and so did [T2](2026-12-13-TYPED-ACTORS-T2.md), the typed builtins behind a flag, and [T3](2026-12-13-TYPED-ACTORS-T3.md), which makes them the default, and [T4](2026-12-13-TYPED-ACTORS-T4.md), which removes the `Int` ones: **done in this repository**; QOS and the app repositories are to be moved; changes the types of every actor program. Confirmed for 1.0 on 9 Dec, reversing the 8 Dec move to §4 |
| `sendArc` becomes `sendFrozen`; `Rc.*`, `--arc`, `FPR_BUILTIN_ARC` go | ARC amendment A1–A5 | `sendFrozen`, `Rc.*` removal and `Debug.arcLive` landed; option C removed `--arc`, `ARC=1` images and `FPR_BUILTIN_ARC`, retaining the ownership pass internally for `--heap-budget` units. The `sendArc` alias is removed (12 Dec): it is an unbound-name error that names `sendFrozen` |
| Native `Bytes` for arbitrary octets, one meaning on native and Sol | D10, amended 8 Dec | native `Bytes` and `Utf8` landed with Sol's operations ([native Bytes](2026-12-09-NATIVE-BYTES.md)); std binary surfaces still use byte strings. The UTF-8-valid `String` guarantee moves to 2.0; 1.0 `String` is bytes |
| One alias scheme or none | D11 | std module aliases, deprecated std copies and `intMax`/`intMin` removed; `sendArc`'s transitional alias is removed (12 Dec) |
| std split by layer, modules moved | Q7 | Layers in `std/layers.tsv` are enforced by the compiler and Sol ([layer gate](2026-12-09-STD-LAYER-GATE.md)); no profile line means Base, and pinned std modules use `std/layer-identities.tsv`. `profile builtin` has a prelude, every Core and Builtin module type-checks under it, and the non-board ones link into one booted image ([Builtin prelude](2026-12-09-BUILTIN-PRELUDE.md)). `std/digest` and `std/term` are split (`std/sha`, `std/termapp`); no module has moved into per-layer folders |
| Effects *gate* and `| pure` / `| trusted pure` / `IO` | Q3 amended 3 Dec; goal amendment 8 Dec | contract-level Q3 landed 3 Dec. The gate freezes at 1.0 even if the named surface stays experimental. Sol now opts in to named effects like other profiles |
| `Shape` / `Refine` declaration formers, S2 before the freeze | formers §1 (5 Dec) | S2 landed ([delivery](2026-12-09-SHAPE-REFINE-S2.md)); `Shape` is spelled `Record` since 9 Dec ([record former](2026-12-09-RECORD-FORMER.md)); the linearity move landed 25 Dec, also at S2: `Handle = Type 1 Int.`, the old place refused with the rewrite ([delivery](2026-12-25-LINEAR-MARK-AFTER-TYPE.md)) |
| Refined results and constructor fields; raw storage for a two-sided refined `Int` field | `Int` amendment A10; formers §11.1 | refined results and constructor fields landed; Shape fields are refused in 1.0 by the 9 Dec decision. Raw storage landed on 24 Dec for Base on 64-bit hosts ([refined fields](2026-12-09-REFINED-FIELDS.md)) |
| Refutable `let` in a block is a compile error | patterns design (2 Dec); goal amendment 8 Dec | refutable block lets are refused; catch-all lint stays a warning through 1.0 |
| Module identity hash moves from FNV-1a-64 to BLAKE3, with a pin/lock migration | Q10, goal amendment 8 Dec | BLAKE3 and `fpr repin` landed 9 Dec ([module hash](2026-12-09-BLAKE3-MODULE-HASH.md)) |
| Trust list is a named transitional policy with a published shrink target; every unsafe function has an explicit `unsafe` signature; stale markers removed; entry/exit ownership is documented | semantics §8; style audit; goal amendment 8 Dec | `approvedLibraries` had 104 paths (90 `std/`, 14 `sol/lib/`), of which five vouched for anything (`std/trust.tsv`, held by `trust.sol` since 25 Dec). **Published 25 Dec** ([page](2026-12-25-TRUST-LIST-TARGET.md)): owner Jasen, target 3 entries at 1.0-rel. **Met 25 Dec:** the list has 3 entries (8 marked functions, 4 contracts), held by `trust.sol` |
| `print` output: stable or not | semantics draft `[decide]` | decided 9 Dec: stable. The conformance cases `print-*` pin the output of each printable kind (12 Dec): scalars, floats, lists, tuples, records, constructors, `Option`/`Result`, `Bytes`, functions, actor handles and `Vector`, float fields of nominal types, the refusals for floats inside structures, and the 4096-byte render trap |
| `String` is the one string namespace; `Str` removed (bare string prims and `Str.*` become `String.*`) | D11; N1, 15 Dec | **decided, not built** ([pre-1.0 audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md) N1, B2) |
| All diagnostics to standard error | N2, 15 Dec | **done** (24 Dec): every command that takes a program leaves standard output empty on a refusal, held by the `refusal-streams` check (audit N2; semantics §7) |
| Legacy CLI spellings removed; `fpr compile` kept; QOS checked first | N3, 15 Dec | **done** (25 Dec): each old spelling is refused with its replacement named, held by the `compile-options` check; QOS was checked first and changes its lines when it moves its pin (audit N3) |
| No privacy modifiers; leading `_` marks "not for use" by convention; helpers such as `parseRest` and `insGo` renamed | N4, 15 Dec | **done** (25 Dec): a name may begin with one `_`, and 1,882 helpers of `std` and the prelude carry it ([marked names](2026-12-25-MARKED-NAMES.md); audit N4) |
| One of each duplicate `Vector.Lin` pair dropped (`get`/`set` kept, `at`/`put` dropped, Ari's pick); the 22 `Int`-only kernels move to an experimental namespace, not 1.0 API | N5, 15 Dec | **done**: the kernels moved on 15 Dec (`Vector.Lin.Experimental.*`), and `at`/`put` went on 25 Dec. Each old name is unbound and its refusal names what to write, held by the conformance cases `vector-lin-kernel-moved`, `vector-lin-at-removed` and `vector-lin-put-removed` (audit N5) |
| Indexing (`!`, `String.at`, `Vector.get`) has a precondition: compile-time refusal when provable, else a run-time guard that raises a runtime error | N6, 15 Dec | **built** (25 Dec): the refusal, and an unproved index as a failed precondition that ends the actor that asked (decided 25 Dec, [decision](2026-12-25-INDEXING-DECISION.md)). **Decided 25 Dec (Jasen): 1.0 ships with Builtin testing an unproved index at run time;** the 139 in the prelude and the std modules it compiles stay on a ledger that may only fall (`std/open-indexes.tsv`). The facts that may refuse a program are frozen at 1.0 (semantics §7) |

Typed `Actor msg` was listed here on 3 December, moved to §4 on 8 December
(1.0 would have frozen the `Int`-handle API), and **moved back** on 9
December: typed actors are in 1.0.

The named effects, handlers, coeffects, mutation-class and capability
surface is **explicitly experimental** and is not a 1.0 freeze item. It does
not discharge the gate row above.

## 4. Can follow in 1.x (additions, or cost only)

| Item | Decided by |
|---|---|
| Generated `Pos.check` / `Pos.must`, then later Refine growth (lengths, cross-field, type arguments, Refine of Refine) | formers §11.2–11.5 |
| Recursion budgets (Base default budget-checked) | [recursion budgets](2026-11-26-RECURSION-BUDGETS.md); 1.0 keeps prove-or-`unsafe` |
| `Byte`, `I8`, `I16`, `I128`, `F16`/`BF16` storage | Q9, Q14 (additive types; `Byte` may be needed earlier by native `Bytes` in §3) |
| Immediates for `Byte` and all-nullary user types | Q12 (representation only) |
| Abstract `Sig` members and type-level conformance | Q2 (additive) |
| `Vector.len` as a precondition atom | Q11 (List and String done) |
| Facts to the optimizer F2–F5 | facts proposal (cost only) |
| The unbounded-`Int` listing (`fpr check`, A10.6) | `Int` amendment A10.6 (additive) |
| `Array n a` | Q9 (needed before the Builtin unsafe tier freezes) |
| Real WCET (cycle model, IPET, `mcycle`, Sol bytecode as a WCET target) and fuel refinements | cost only; 1.0 ships `| work` / `| alloc` / `| live`, not a board-falsifiable bound |
| Payload-free `Enum.*` / derived `<` | patterns design (additive) |
| Compiler-gated automatic `map` / `fold` and VList lowering | after Layer 1 `parMap` is measured |

The UTF-8-valid `String` guarantee (original D10) is **2.0**, not 1.x. Q3's
type-level effect bit is **2.0**.

FPRLive, Server.qa, Native Main / Shell.qa / Editor.qa, debug
instrumentation, Lean 4 formalisation, and finishing the compiler-pipeline
cleanup are **not** 1.0-rel language-freeze gates
([goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §§1.11–1.12).

## 5. Decisions this page asked for, and the answers (8 December)

1. **The rule in §1.** Accepted as written. **9 December:** the rule takes
   effect at the release: until 1.0-rel is tagged, breaking changes still land.
2. **The exit criteria in §2**, including criterion 4's two weeks and
   criterion 5 (QOS on the release). Accepted as written. Criterion 8 (the
   6 December use gate and `fprmeta` path intent) is added.
3. **Effects and Q3.** Already decided 3 December: Q3 is a contract-level
   property for 1.0 (option A of the [Q3 page](2026-12-03-Q3-PURITY-AND-EFFECTS.md));
   the bit on function types moves to 2.0. The 8 December amendment freezes
   the gate and `| pure` / `| trusted pure` / `IO`, keeps the named surface
   experimental, and requires Sol to opt in.
4. **D10 order.** Native `Bytes` first, before the freeze. The UTF-8-valid
   `String` guarantee moves to 2.0; 1.0 says a `String` is bytes.
5. **Q4 order.** Typed actors are not a 1.0 breaking change. The current
   actor API is frozen; a typed wrapper ships in 1.x.
   **Reversed 9 December (Jack):** typed actors are in 1.0. The `Int`-handle
   API is replaced before the freeze; the row is back in §3.
6. **`print` output.** **Decided 9 December:** `print` output is stable: it
   is part of what the freeze in §1 covers.
