# FP-RISC v1.0 amendment: `Int` by meaning and by size, and what was added since 27 November

Kind: **spec amendment** to the living register [2026-11-19-V1-CORE-SPEC.md](2026-11-19-V1-CORE-SPEC.md) and the draft [v1.0 semantics](2026-11-26-V1-SEMANTICS.md). Part A amends §1.2 and two carried-in decisions about `Int`. Part B records what landed after the last status update (26 and 27 November) and which clause each addition touches. Read against fprisc `main` at `3c19492c`.

Status: **Part A decided** (Jack, 2 Dec 2026). A0 is the owner's direction ("conceptually a BigNum by default, but it should compile to unboxed machine integers if size is bounded, which is expected in most cases"), and the seven decisions of §A10 were taken the same day, each as proposed. **Part B: a status record**, with no new decisions except where a row says one is needed. Nothing in the code changed with this page; §A12 records the work that followed.

**Amended 8 December 2026** ([v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
§§1.3, 1.5): A10.4 (refined types in results and fields) and A10.3 (raw
storage for a two-sided refined `Int` field) are **1.0 must-land**, not 1.x.
The UTF-8-valid `String` guarantee (D10) moves to **2.0**; 1.0 `String` is
bytes, and native `Bytes` still lands before the freeze.

Three statements below were checked by running programs on macOS arm64 on 2 December and are marked *(run)*. Everything else is from the pages it links and from the code.

---

## Part A. `Int`

### A0. The principle

`Int` is the mathematical integers. That is its only meaning: no program can observe how a value is held, and no operation on `Int` wraps, saturates or traps on size.

The representation is the compiler's choice, made from what it can prove about a value's size:

| Form | When | Cost of `+ - *` | Heap |
|---|---|---|---|
| **Raw** machine word | the value is proved to lie in an interval that fits | one instruction | none |
| **Tagged** small word `(n<<1)\|1` | not proved, or the value sits in a uniform slot | tag test, overflow branch, slow-path call site | none while the value is small |
| **Big** integer (`T_BIGINT`) | the value is outside the small range at run time | per limb | yes |

The expected case is the first row. The second and third exist so that an unproved program is still correct.

This restates §1.2's title ("exact, raw fast path, promote on overflow") with the weight moved. The 19 November text treats the tagged form as the default and the raw form as an optimisation for locals. Under A0 the raw form is the intended result wherever a bound is known, and a tagged `Int` in a hot path is something the tools should be able to explain.

"Unboxed" needs care as a word. A tagged small `Int` is already not on the heap. What it still pays is the tag test, the overflow branch and the slow-path code at every operation, and it keeps later passes from treating the value as a plain word. "Raw" below means none of that.

### A1. What "bounded" means

A value is bounded when the compiler has **both** a lower and an upper bound for it, as an interval `[lo, hi]` attached to the binder.

One bound is not enough. `above : (n : Int | n > 0)` keeps its exact subtraction, because `n` may be `2^70` ([assume facts](2026-12-01-ASSUME-FACTS.md)). This is the main practical consequence of A0: `n >= 0` on its own buys nothing for representation.

Where bounds come from, in the order they exist today:

| Source | Example | Today |
|---|---|---|
| Literals | `7` | used inside one function |
| Guards and comparisons | `i >= 0, i < 100` | used inside one function (`Codegen/Interval.hs`) |
| Preconditions and `require` | `(i : Int \| i >= 0 and i < 100)` | stated at function entry since F1 (1 December) |
| A String's length | `i < len s` | since 2 December; a List's length is not stated |
| Producers | `charAt` gives `0..255`, `strlen` gives `>= 0` | used |
| Loop induction | a counter stepped towards a bound | used, inside the loop |
| Arithmetic on bounded operands | `i + 1`, `a * b` | used when the result's interval fits |
| Fixed-width conversions | `I32.toInt x` lies in the 32-bit range | **not used** |
| Refined aliases | `Pos = Type (n : Int \| n > 0)` | expand to parameter preconditions; as a result type, to a postcondition (9 Dec, A5) |
| Measures | `(n : Int \| measure n)` | **not used** for ranges |

### A2. Where the bound has to travel

Today a bound lives inside one function's IR and is lost at every boundary. A0 only becomes true "in most cases" when bounds cross those boundaries. In order of value:

1. **Function parameters and results within a unit.** A bounded parameter arrives raw; a bounded result returns raw. This is stage F2 of [facts to the optimizer](2026-12-01-FACTS-TO-THE-OPTIMIZER.md) (an interval on `Int` binders in typed Core, kept through inlining and monomorphisation).
2. **Across units.** A result range in the per-function summary, stage F4. The convention part needs a QOS pin trial.
3. **Fields.** See A4.
4. **Uniform slots** (`List` elements, type-variable fields, closure captures, `Map` keys and values, actor messages) stay tagged. The value is still not on the heap while it is small, and reading it into a bounded binder makes it raw again.

### A3. Which interval fits

Decided (A10.2): a binder is raw when its interval fits the **small range** (63-bit signed on 64-bit targets, 31-bit on RV32), which is today's rule, and no wider.

The alternative is the full machine word. It would let a 64-bit hash or a product of two 32-bit values stay raw, but a raw value outside the small range cannot be tagged without allocating, so every move into a uniform slot would need a range test. The small range keeps "raw to tagged" a shift and an or.

Intermediate results follow the same rule one operation at a time. With `0 <= a, b < 2^31` the product `a * b` fits and is one `mul`. With `0 <= a, b < 2^40` it does not, so that one multiplication is exact (tagged, may promote) and its result is unbounded until something bounds it again. Nothing is refused and nothing wraps.

A loop accumulator is the common unbounded case: `acc + x` over a list has no static bound. The guarded raw-word loop copies ([raw Ints](2026-11-22-RAW-INTS.md)) stay as the answer there: the loop runs on raw words behind a fit test and leaves for the exact loop when a step does not fit.

### A4. Fields

Carried-in decision today: "raw fields only for fields declared with a fixed width", and §1.2 says a field declared `Int` stays tagged.

Decided (A10.3): a field whose declared type is a **bounded refined `Int`** is stored raw, by the same layout mechanism that stores `I64` fields raw (`fpr_layout_raw_mask`). A field declared plain `Int` stays tagged, since it may hold a big integer.

This needs refined types to be legal in fields, which they are not today *(run)*: `R = Type (R { k : Pos })` is refused with "a refined type can only be a parameter's type (nothing checks it there)". Making them legal means a check where the record is built: proved, refused when provably false, or one blamed run-time check, the same three outcomes as a call.

*Status (9 Dec 2026):* constructor fields are built ([refined fields](2026-12-09-REFINED-FIELDS.md)): the field takes the base type, construction is proved, refused or one blamed check, and a pattern that binds the field knows the predicate. Record (`Shape`) fields are refused in 1.0, with a message that points to a constructor field (decided by Jack, 9 Dec). *24 Dec 2026:* raw storage is built for Base on 64-bit hosts, the programs that store `I64` fields raw ([refined fields](2026-12-09-REFINED-FIELDS.md#raw-storage-of-a-bounded-field-24-december-2026)).

### A5. Results

Refined types are also refused as results today *(run)*: `f : Int -> Pos` gives the same message. A bound on a result is what lets a caller keep a value raw without re-proving it, so A0 needs it.

Decided (A10.4): a refined result type is a **postcondition**. It is checked where the function returns (proved, refused, or one check that blames the function itself), and it is a fact at every call site. A result range inferred by the compiler, with no annotation, is the F2 and F4 route and needs no new syntax.

*Status (9 Dec 2026):* implemented for refined aliases as result types ([refined results](2026-12-09-REFINED-RESULTS.md)). The fact reaches a call site through a bind (`k = f x`), not yet through a call nested in an argument. The bound is not yet used to keep the result raw.

### A6. Leaving a bound is never silent

This is the difference between a bounded `Int` and a fixed width, and the spec should say it in one place:

- `I64` wraps by contract (D4). `x + 1` at the top of the range is the bottom of the range.
- A bounded `Int` is still an integer. `x + 1` at the top of its bound is the next integer. The result no longer has that bound, so it is held exactly, and if it is then passed where the bound is required, that is a precondition like any other: proved, refused at compile time, or one reported run-time check.

So a declared bound never changes a program's answers. It can only add a check at a boundary, and remove work everywhere the bound is known.

### A7. What contradicts A0 today

These are defects under A0 and should close before the numerics part of the spec is frozen. The first two were checked on 2 December *(run)*.

| Defect | Today |
|---|---|
| Literals | a decimal literal above `4611686018427387903` is a parse error |
| `parseInt` | `parseInt "99999999999999999999999"` answers `999999999999999999`: it stops reading and reports no failure |
| Shifts | `Int` shifts need a count in `0..XLEN-1`, refuse a big operand, and a left shift drops high bits (§1.9 gaps) |
| Float to `Int` | `F64.toInt` traps outside the small range and never gives a big integer (§1.9 gaps) |

Arithmetic itself is right: `4611686018427387903 * 4` squared prints `340282366920938463315800654842091798544` *(run)*.

### A8. Bounded units, cost and Sol

Unchanged from §1.2, restated because A0 leans on them:

- **Builtin, WCET and no-heap units** refuse any `Int` operation not proved to stay small. Under A1 the way to satisfy that is a two-sided bound or a fixed width.
- **Cost.** A raw or tagged operation has constant cost. A big-integer operation is charged per limb. The static analyser treats a reachable promotion as unbounded.
- **Sol** has the same meaning for `Int` (Q6). How Sol holds a value is its own business.

### A9. Seeing what was not bounded

If the raw form is the expected case, a programmer needs to find the places where it was not reached. Decided (A10.6): `fpr check` can list, on request, the `Int` operations in a function that were left exact and the binder whose bound was missing. The [decline census](2026-12-01-DECLINE-CENSUS.md) already counts these sites over a corpus (4,195 integer operations with an out-of-line path on the 23 programs, after the 2 December change); this is the same count per function, with names.

### A10. Decisions

All decided by Jack on 2 Dec 2026.

1. **A0 is the first statement of §1.2.** Decided.
2. **The raw form covers the small range** (63-bit signed on 64-bit targets, 31-bit on RV32), not the full machine word (A3). Decided. A wider raw form for locals that never reach a uniform slot may be added later without changing meaning.
3. **A field whose type is a bounded refined `Int` is stored raw**; a plain `Int` field stays tagged (A4). Decided. This amends the carried-in decision "raw fields only for fields declared with a fixed width".
4. **Refined types are allowed in results and in fields** (A4, A5), checked at return and at construction with the usual three outcomes: proved, refused, or one blamed run-time check. Decided.
5. **The four defects of A7 close before the numerics part of the spec is frozen.** Decided. **`parseInt`** was first decided as `String -> Option Int`. **Replaced later the same day** (Jack, 2 Dec 2026): native `parseInt` takes Sol's meaning, `String -> Int`, a whole decimal integer of any size, and anything else stops the program; the checked parses (`String.toInt`, Sol's `Try.parseInt`) answer a `Result`. See [`Int` is exact at its surface](2026-12-02-INT-EXACT-SURFACE.md).
6. **`fpr check` lists, on request, the `Int` operations left exact** in a function and the binder whose bound was missing (A9). Decided; it follows F2.
7. **An `Int` at a foreign boundary** (`--export`, a HAL declaration) must carry a bound that fits the C type, or be a fixed width; otherwise it is refused. Decided in principle: what the code does today has not been examined, and the rule is to be confirmed against it before it is implemented.

### A11. Order of work

Nothing here is scheduled by this page. The natural order follows the stages already proposed:

1. F2: intervals on typed binders, raw parameters and results inside a unit.
2. Refined types in results (A5), then in fields with raw storage (A4).
3. The A7 defects, alongside, since they are independent.
4. F4: result ranges across units, with the pin trial.
5. A9, once F2 gives it something to report.

### A12. Work that followed

- 2 December: [`Int` is exact at its surface](2026-12-02-INT-EXACT-SURFACE.md). All four defects of A7 are closed: literals, shifts, float conversion and `parseInt`.

---

## Part B. Added since 27 November

The core spec's status was last brought up to date on 26 November. These are the additions since, with the clause each one touches. "Stale" means the register's status text is now wrong and should be corrected at its next status update; the decided text is not affected unless the row says so.

### B1. Language and checking

| Addition | Page | Touches |
|---|---|---|
| Preconditions rule: proved is free, provably false is refused (`1 / 0`, a literal violating a user precondition), unproved is one blamed check | [conformance and defects](2026-11-26-V1-CONFORMANCE-AND-DEFECTS.md) | Updated 24 Dec: unproved obligations are refused in Builtin and in functions with a time budget ([proved preconditions](2026-12-24-PROVED-PRECONDITIONS.md)). |
| `len` as a precondition atom for `List` and `String`; predicates may name earlier and later parameters; difference reasoning (`i + 1 <= n`) | [offsets and len](2026-11-30-PRECONDITION-OFFSETS-AND-LEN.md), [gaps and std](2026-11-30-PRECONDITION-GAPS-AND-STD.md) | Q11 is **done for `List` and `String`**. `Vector.len` is not an atom (a `Vector` is linear). |
| `require cond "msg"` in a body; refined aliases `Pos = Type (n : Int \| n > 0)`; predicates on `I32`/`I64` parameters | [require, aliases, widths](2026-11-30-PRECONDITION-REQUIRE-ALIASES-WIDTHS.md) | New surface the spec and the semantics draft do not have. `require` is a reserved name. Part A (A4, A5) proposes extending aliases. |
| A proved predicate is a trusted fact in an ordinary build and a trap in a check build (`FPR_ASSUME_CHECK=1`) | [assume facts](2026-12-01-ASSUME-FACTS.md) | A **trust rule** the semantics draft needs: a function called from outside the program by symbol is not checked. |
| `==` refused at a type holding a float, through polymorphic callers too | [decisions implemented](2026-11-27-V1-DECISIONS-IMPLEMENTED.md), [polymorphic float equality](2026-11-27-POLYMORPHIC-FLOAT-EQUALITY.md) | Semantics draft defect closed. |
| String comparison by byte order; `fn _ ->`; guards on local functions | [decisions implemented](2026-11-27-V1-DECISIONS-IMPLEMENTED.md), [local guards](2026-11-27-LOCAL-GUARDS.md) | Semantics draft, forms and order. |
| A linear value cannot be rendered, dropped or sent (`sendLinear` moves) | [decisions implemented](2026-11-27-V1-DECISIONS-IMPLEMENTED.md) | Semantics draft defect closed. |
| The measure checker refuses a recursive function used as a value in its own group | [measure and partial application](2026-11-29-MEASURE-PARTIAL-APPLICATION.md) | Semantics draft, safety rule. |
| The conformance suite exists: 25 cases, known failures empty | [conformance and defects](2026-11-26-V1-CONFORMANCE-AND-DEFECTS.md) | §4 and §5.5 stage 0 say "does not exist": **stale**. |

### B2. Text and numbers

| Addition | Page | Touches |
|---|---|---|
| Sol strings count UTF-8 bytes, as native does | [Sol byte strings](2026-11-27-SOL-BYTE-STRINGS.md) | §4 row "one meaning on native and Sol": indexing is **done**; validity checking is open. |
| Sol floats are `F64` with one typing; mixing `Int` and `F64` is a type error; `Num.div` answers an `F64` | [Sol F64](2026-11-27-SOL-F64.md), [step 2](2026-11-27-SOL-F64-STEP-2.md), [Num.div](2026-12-01-SOL-NUM-DIV.md) | Q6 (identical meaning for shared operations). |
| Float maths: `tan asin acos atan atan2` native, the kernels ported to Sol bit for bit, `pow` within one ulp, no fused multiply-add in the runtime | [float maths parity](2026-11-27-FLOAT-MATHS-PARITY.md), [pow](2026-11-27-POW-AND-STANDALONE-SCRIPTS.md) | §1.7. The spec does not yet say that float results are the same on every target; the code now behaves that way. **Needs a decision** on whether that is a 1.0 guarantee. |
| `I32` conversions in raw units | [raw I32](2026-11-30-RAW-I32.md) | §1.8, Builtin tier. |

### B3. Libraries, packages and tools

| Addition | Page | Touches |
|---|---|---|
| `fpr pkg`: source-only packages from a static registry, exact versions, a lock file, archives verified by SHA-256 | [fpr pkg](2026-11-30-FPR-PKG.md) | Q10 says packages are "identified by hash". Packages are named by version and verified by hash. **Needs a line** in Q10 saying which is the identity. |
| `parMap` and `parMapReduce` in std/list, explicit, pure callbacks, results in order | std/list | The carried-in decision names `parMap`/`parFold`. The fold landed as `parMapReduce`; both are declared `unsafe`. |
| One library for native and Sol: `std/jsondoc`, `std/test`, `std/ui` | [Sol std libraries](2026-11-27-SOL-STD-LIBRARIES.md) | Q6, Q7. |
| std/live in-turn commands; app `update` functions made pure | [MVU effects](2026-11-29-MVU-EFFECTS.md) | Above the core spec's layers; listed for Q3 (effects), which it works around by convention. |
| Releases 0.16.0 and 0.17.0, with Linux x86-64 and ARM64 archives | [0.16.0](2026-11-27-FPRISC-0.16.0-RELEASE.md), [0.17.0](2026-11-29-FPRISC-0.17.0-RELEASE.md) | [Version names](2026-11-26-VERSION-NAMES.md): two more 0.x releases before 1.0-rel. |

### B4. Compiler

| Addition | Page | Touches |
|---|---|---|
| The typed lowering is emitted where its plan is the lowered Core (2,315 of 2,480 typed functions in the logbook example) | [typed lowering authoritative](2026-12-01-TYPED-LOWERING-AUTHORITATIVE.md), [plan normalisation](2026-12-01-TYPED-PLAN-NORMALIZATION.md) | §5 "two lowerings still": the erased lowering is now the fallback and the comparison, not the source of emitted code, for those functions. |
| The decline census, and facts from the checkers reaching the optimizer (F0, F1) | [decline census](2026-12-01-DECLINE-CENSUS.md), [facts proposal](2026-12-01-FACTS-TO-THE-OPTIMIZER.md) | §1.2 "raw word when proven small": the proof now starts from preconditions as well as guards. Part A builds on it. |
| The buddy header is 8 bytes at both word sizes | [RV32 buddy alignment](2026-11-30-RV32-BUDDY-ALIGNMENT.md) | §1.3 relies on 8-aligned heap objects; RV32 did not have them. |

### B5. Open items listed on 2 December (historical)

`Byte`, `I8`, `I16`, `I128`, `F16`/`BF16`; shift names and masking (Q15); typed `Actor msg` (Q4); the effect bit (Q3); abstract Sig members (Q2); the std layer split (Q7); the ARC amendment's A1 to A5; D11 and the alias schemes; the definition of "the freeze" and the exit criteria of 1.0-rel.

**30 December status.** Q15 shift behavior is covered by `int-exact-surface`.
Typed actors shipped under Q4, the std layer gate enforces Q7 import
boundaries, and the ARC removal check covers A1–A5. The release criteria
define the freeze and its exit gates. See the [core status register](2026-11-19-V1-CORE-SPEC.md#4-implementation-status-where-the-code-does-not-match-yet)
and [release criteria](2026-12-03-V1-RELEASE-CRITERIA.md) for current status.
