# What 1.0-rel requires: the freeze and the exit criteria (draft)

3 December 2026. Kind: **proposal for the owner**. Nothing here is decided.
The [core spec](2026-11-19-V1-CORE-SPEC.md) says that the exit criteria of
1.0-rel and the meaning of "freeze" are "not defined anywhere"; this page
proposes both, and sorts every open item from the spec, its amendments and
the semantics draft by them. Read against fprisc `main` at `46c08cbf`.

## 1. The rule proposed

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

## 2. Exit criteria proposed

1.0-rel ships when all of these hold:

1. Every item in §3 is done, or moved to §4 by an owner decision.
2. **Conformance.** Every `[decided]` and `[is]` clause in the spec and the
   semantics page has at least one case in `tests/conformance/` (today: 26
   cases, not mapped to clauses).
3. **Sol parity.** Each shared operation has a native/Sol differential case
   (Q6); today `fmath-parity`, `std-shared` and the conformance runs cover
   part of it.
4. **CI green on `main`**, including `compile-budget`, for two weeks.
5. **QOS on the release.** QOS's `fprisc.lock.json` names the release commit
   after a pin trial that passes.
6. **Archives** for macOS ARM64 and Linux x86-64 and ARM64, signed index
   entries, `fprmeta` able to install all three.
7. **The pages say what the code does.** The spec's status sections and
   [the `Int` amendment's Part B](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md)
   are brought up to date, and every `[defect]` in the semantics page is fixed
   or decided.

## 3. Must land before 1.0-rel (they break existing programs)

| Item | Decided by | Status |
|---|---|---|
| `Vec.*` becomes `Vector.*` | Q18 | not started |
| HAMT is `Map`, the tree is `SortedMap`; `MutMap`/`HashMap` names go | Q8, Q17 | not started |
| Shift names, and fixed-width shift counts as a precondition instead of masking | Q15 | `Int` shifts done (2 Dec); fixed-width masking and the `shr`/`sar` names not done |
| Named truncations are `truncN` | Q16 | `trunc` exists under the old names |
| Typed `Actor msg`; `spawn` and `send` stop taking `Int` | Q4 | design page: [typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md) (2 Dec), not implemented; changes the types of every actor program. Confirmed for 1.0 (9 Dec) |
| `sendArc` becomes `sendFrozen`; `Rc.*`, `--arc`, `FPR_BUILTIN_ARC` go | ARC amendment A1-A5 | in progress (8 Dec): done: `sendFrozen` (sender share released at its turn, linear/Vector messages refused at compile time, #179), `Rc.*` (#177), `arcLive` -> `Debug.arcLive` (#178). Jack chose option C for `--arc` (8 Dec 2026): the ownership pass stays internal for `--heap-budget` library units; the `--arc` flag, `ARC=1` images and `FPR_BUILTIN_ARC` go. Open: that work |
| `String` is valid UTF-8, with a native `Bytes` for arbitrary bytes | D10 | in progress (9 Dec): native `Bytes` and `Utf8` landed with Sol's operations ([native Bytes](2026-12-09-NATIVE-BYTES.md)). Jack decided (8 Dec 2026): `chr` stays a byte maker, and slicing stays byte-based until 2.0. Open: moving std/binary, std/ws and std/digest from `chr` byte strings to `Bytes`; validation |
| One alias scheme or none | D11 | done (8 Dec, ari/d11-no-aliases): the std module aliases, the deprecated std copies and `intMax`/`intMin` are gone, their old names errors that name the replacement; `sendArc`'s alias goes with the ARC removal |
| std split by layer, modules moved | Q7 | std consolidated 107 to 66 instead; no layer declared. **9 December:** layers are declared in `std/layers.tsv` and enforced by the compiler and by Sol ([layer gate](2026-12-09-STD-LAYER-GATE.md)); a program with no profile line is Base (decided 9 December); pinned std modules take their layer from the release-owned `std/layer-identities.tsv`; `profile builtin` has a prelude, every Core and Builtin module type-checks under it, and the non-board ones link into one booted image ([Builtin prelude](2026-12-09-BUILTIN-PRELUDE.md)); `std/digest` and `std/term` are split (`std/sha`, `std/termapp`). No module has moved into per-layer folders |
| Effects and coeffects: the reserved words and contract syntax | effects proposal (2 Dec), milestones 1-6 landed | landed; the [implementation review](2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md) (3 Dec) says it is not Q3 and does not discharge it, see §5 |
| Patterns and payload-free enums | design (2 Dec), slice 1 landed | in progress; any new reserved word or changed pattern meaning must land before |
| `print` output: stable or not | semantics draft `[decide]` | decided 9 Dec: stable. Open: conformance cases that pin the output of each printable kind |

## 4. Can follow in 1.x (additions, or cost only)

| Item | Decided by |
|---|---|
| `Byte`, `I8`, `I16`, `I128`, `F16`/`BF16` storage | Q9, Q14 (additive types; `Byte` may be needed earlier by D10's `Bytes`) |
| Immediates for `Byte` and all-nullary user types | Q12 (representation only) |
| Abstract `Sig` members and type-level conformance | Q2 (additive) |
| `Vector.len` as a precondition atom | Q11 (List and String done) |
| Facts to the optimizer F2-F5 | facts proposal (cost only) |
| Refined types in results and fields, raw bounded fields, the unbounded-`Int` listing | `Int` amendment A4, A5, A9 (additive) |
| `Array n a` | Q9 (needed before the Builtin unsafe tier freezes) |
| WCET and fuel refinements | cost only |

## 5. Decisions this page needs

1. **The rule in §1.** Accept, or name a different meaning of "freeze".
   **Decided 9 December:** accepted. The rule takes effect at the release:
   until 1.0-rel is tagged, breaking changes still land.
2. **The exit criteria in §2**, item by item. Criterion 4's two weeks and
   criterion 5 (QOS on the release) are the ones most likely to be argued.
3. **Effects and Q3.** Q3 decided "an inferred two-level effect (pure /
   effectful) carried on function types". The effects proposal landed
   explicit named effects and coeffects instead, and its implementation
   review (3 Dec) finds that it does not discharge Q3 and that there are now
   several purity-like notions to reconcile. Say whether Q3 still stands
   beside it, and whether inference of `pure` is part of 1.0.
   **Decided 3 December:** Q3 is amended to a contract-level property for 1.0
   (option A of the [Q3 page](2026-12-03-Q3-PURITY-AND-EFFECTS.md), built the
   same day); the bit on function types moves to 2.0.
4. **D10 order.** Native `Bytes` first, then validity; or move D10 to 2.0
   and say in 1.0 that a `String` is bytes.
5. **Q4 order.** Typed actors are the largest breaking change left (design
   page written 2 Dec); confirm they are in 1.0 rather than 2.0.
   **Decided 9 December:** typed actors are in 1.0.
6. **`print` output.** **Decided 9 December:** `print` output is stable: it
   is part of what the freeze in §1 covers.
