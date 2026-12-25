# WCET from a target timing manifest: intent (12 December 2026)

Kind: intent. **Status, 24 December: Phase 0 is implemented**, following the
recommendations of D1 and D3 to D7 ([cost verdicts](2026-12-24-COST-VERDICTS.md),
[proved preconditions](2026-12-24-PROVED-PRECONDITIONS.md)); cycle bounds took
their first step in [`fpr wcet`](2026-12-12-FPR-WCET.md). Sections 3 and 4
describe the compiler before that. This page plans the work the
[10 December WCET review](2026-12-10-WCET-REVIEW.md) ranked (F1 to F7) and
binds its last step (F7) to a concrete, machine-readable hardware model:
the `schema_version: 1` timing manifest of
[hyperswine/hdl #4](https://github.com/hyperswine/hdl/pull/4) (open, not merged
when this was written; head `1657b43e`, branch `ari/rv32imac-wcet-manifest`).
Facts about this repository are checked against `origin/main` at `8ef6613f`
(`fpr 0.23.0-dev`). Facts about the manifest are read from the two committed
files at that head (`boards/tangnano20k/rv32imac/wcet/rv32imac-27mhz.json` and
`...-54mhz.json`) and from the "WCET timing manifest" section of that board's
README. Anything not run is marked **not probed**. Decisions for Jack are in
section 8; nothing in sections 4 to 7 starts until they are made.

## 1. Goal and non-goals

**Goal.** Move from "an upper bound on abstract operations" to a bound that a
board can falsify: a compiled FP-RISC function for the RV32IMAC core on the
Tang Nano 20K has a worst-case **cycle** bound derived from the code the
backend emits and from a timing manifest the hardware repository generates,
and a test runs that function on the CXXRTL board model between two
`csrr mcycle` reads and fails if `measured > predicted`. Wall-clock time is
that cycle bound times the manifest's exact clock period.

The first target is the core in `hyperswine/hdl` because it is the one target
whose timing is deterministic by construction (no cache, no predictor, no
pipeline, one bus master, a fixed 33-cycle divider; the manifest's
`architecture` block says so and the emitter checks each class on the RTL).
That makes a sound model small enough to build and to test exhaustively.

**Non-goals.**

- Not a 1.0-rel item. The [goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
  §1.10 puts a cycle model, IPET, a `mcycle` check and Sol bytecode as a WCET
  target in 1.x, "cost only". Phase 0 is the exception that matters for 1.0:
  it stops the tool printing `PROVEN` for things it has not proved.
- Not a cache or pipeline model. The cached-SDRAM simple-risc `fprisc-48`
  preset of the [roadmap](2026-11-07-RESOURCE-CONTRACTS-WCET-AND-QOS-ROADMAP.md)
  T1 to T3 stays the long-term reference target (core spec, goal amendment
  §1.10). This work does not replace it; decision D9 asks whether the uncached
  core is a stepping stone.
- Not a Sol cycle model. Sol runs on a VM. It gets an honest answer about
  `| work` (section 4, G4), not cycles.
- Not interrupts, DMA, a second bus master, or SDRAM operating-envelope
  qualification. The manifest says `interrupts: false`; a bound is stated
  under that assumption and the report prints it.
- Not a change to the hardware. The manifest is an input; if it is wrong the
  fix is in `hdl`.

## 2. Three units, kept apart

The review's central finding is that one number is made to stand for three
things. From here on they are separate quantities with separate names in
every report.

| Unit | What it counts | Comes from | Says |
| --- | --- | --- | --- |
| **ops** | abstract operations: one per Core node or primitive in `primCostOf` | `compiler/Cost.hs`, the declared `\| work` | a portable, target-free resource contract. Kept as is, after Phase 0 makes it sound. |
| **cycles** | target clocks (`mcycle` units) on one core and board | the lowered RV32 stream priced by the manifest's `cycle_model` and `instruction_classes`, plus `dynamic_stalls` | a bound `mcycle` can contradict |
| **ns** | wall-clock nanoseconds | cycles times `cycle_period_ns_fraction`, an exact rational | a time budget (`budget main 5ms`) |

ns must come from cycles on a cycle-timed target, never from ops times a
constant. The existing `ns_per_op` path stays for hosts with no cycle model
(`tests/manifests/host*.fprt`) and is labelled an estimate (Phase 0, G3). The
conversion uses the fraction ([1000, 27] at 27 MHz, [500, 27] at 54 MHz) so no
decimal rounding enters a bound; `cycle_period_ns` (37.037037, 18.518519) is
display only.

## 3. Where things stand on `8ef6613f`

I re-ran the review's probes with the `fpr 0.23.0-dev` binary built from this
commit. The cost sources are unchanged since the review's commit `6ceab020`: the
diff of `compiler/Cost.hs`, `Manifest.hs`, `Resource/`, `Codegen/Bounds.hs`,
`Precond.hs` and `Codegen/IR.hs` is empty. (`compiler/Compile.hs`,
`Compiler/Compile/Support.hs` and `Compiler/Editor.hs` changed by about 110
lines in that range; I re-read the lines cited below, not the whole diff.) Reproduced:

| Review | Probe | Output on `8ef6613f` |
| --- | --- | --- |
| G1 | `fact` (Int product, `\| alloc fact <= 0`) | `declared work <= 5·max(0, n) + 5 ... PROVEN` and `declared alloc <= 0 derived 0 PROVEN`; running it prints `815915283247897734345611269596115894272000000000` |
| G1 | `wide x = I64.toInt x` | `declared alloc <= 0 derived 0 PROVEN`; prints `9223372036854775807` |
| G2 | `eql a b = a == b` on `List Int` | `eql work <= 1`, `declared work <= 2 derived 1 PROVEN` |
| G4 | `profile sol.` `inc n = n + 1 + 1 + 1` with `\| work inc <= 1` | `fpr run` prints `4`, exit 0 |
| G6 | `d a b = a / b` with `\| work d <= 3` | `d: declared work <= 3 derived 1 PROVEN`; `d 7 (6 - 6)` prints `[ERR] division by zero` and `*** FPRISC PANIC [actor 0]: division by zero ***` |

(The probe sources are the review's, section 3. G3, G5 and G7 to G11 I did not
re-run; their code paths are unchanged, and the cites below are re-checked.)

Corrections and additions to the review, found while grounding this page:

1. **Path.** `runCostAnalysis`, which prints the time verdict (`PROVEN within
   budget`, `OVER budget`), now lives in `compiler/Compiler/Compile/Cost.hs`,
   not `compiler/Compile.hs`. `Compile.hs` still builds `costInput` with
   `PreserveCallbacks` (line 703) while the backend uses `SpecializeCallbacks`
   when `cgSpecialize` is set and ARC is off (line 704): the G5 gap, confirmed.
2. **Comparisons share G1.** `Codegen/IR.hs` classes `OArithVal`, `OBitVal` and
   `OCmpVal` as `RuntimeCall` because the slow path promotes to or compares
   `T_BIGINT` (lines 357, 363, 366), and `OEqVal` is the deep structural
   compare (231, 367). `primCostOf` prices `< <= > >= == !=` at one op beside
   `+ - * / %`, so the bignum slow path is outside the model for compares too.
3. **"Small" depends on the target word.** The core spec (§1.2, Int row) makes
   a tagged immediate 63-bit on RV64, x64 and A64 and **31-bit on RV32**. An
   "Int is provably small" fact is therefore relative to the target. On the
   hdl core even `I32.toInt` of a large `I32` can leave the 31-bit range
   (**not probed**; follows from the spec's range).
4. **Decisions that already exist.** Three of the review's open questions are
   decided on paper and not implemented:
   - Core spec §1.2, "No-heap / bounded units": promotion is **forbidden**;
     the compiler must prove each `Int` operation small or reject the unit
     with "use `I32`/`I64`". The same section: the analyser "treats any
     reachable promotion as unbounded unless the operand range is proven".
   - [V1 semantics](2026-11-26-V1-SEMANTICS.md) §7 (decided 26 Nov): a proved
     precondition costs nothing; a decidably false one is refused everywhere
     (rule 2, so `1 / 0` does not compile); an unproved one is refused in
     Builtin and bounded units (rule 3) and is one reported run-time check in
     Base and above (rule 4). Rules 2 and 3 are "not implemented", and
     "bounded unit has no definition, declaration syntax or enforcement point
     yet" (the page's own words).
   - Goal amendment §1.10: real WCET is 1.x.
   So review questions 1 and 3 reduce to: define "bounded unit" (D3) and
   implement rules 2 and 3.
5. **The roadmap's T-steps assume the cached core.** T2 and T3 mention cache
   lookup, refill and writeback; the hdl core has none, which removes those
   obligations for this target and makes `timing_anomalies: false` checkable.
6. **An RV32 image path exists but is for another core's memory map.**
   `machine/builtin/tangnano20k/` (with `targets/tangnano20k-{bram,sdram}.json`,
   a *memory-admission* manifest that is also `"schema": 1` and must not be
   confused with the timing manifest) links RAM at `0x80000000` (64 KiB, or
   8 MiB for `link-sdram.ld`), builds with `-march=rv32im_zicsr_zifencei` or,
   with `BUILTIN_RVC=1`, `rv32imc_zicsr_zifencei` (Makefile 380 to 392), and
   its `machine.c` is written for SimpleRisc. The hdl board's map is a
   read-only 8 KiB BRAM boot ROM at 0, a status register at `0x10000000` and
   SDRAM at `0x80000000`, and the hdl tests preload SDRAM from a binary
   (`tests/rv32imac/wcet_sim.cc`). A board-specific link script and boot stub
   are part of Phase 2.
7. **No JSON reader in `compiler/`.** `fp-risc.cabal` has no `aeson`, and
   `grep -rln "Json" compiler` finds nothing. The loader needs one (D8).

## 4. Closing the soundness gaps

Each row names the gap, the change, where it lands and how it is shown fixed.
G numbers are the review's. "Phase" is section 7.

| Gap | Change | Phase | Evidence it is closed |
| --- | --- | --- | --- |
| **G1** unbounded `Int` at one op, zero bytes | In `primCostOf` (`compiler/Cost.hs` 345) price plain-`Int` `+ - * / %`, the ordering and equality operators, `I64.toInt`, `I32/I64.truncN` into `Int`, and `parseInt` (today `1 + len` work, 0 alloc) as ω(bignum) unless the operand range is proven small for the **target word** (31 bits on RV32). Discharge from facts the checkers already hold (`Codegen/Interval.hs`, refinements, `measure` preconditions) in a follow-up. Fixed-width `I32`/`I64` arithmetic is unchanged (core spec: "Fixed widths are always legal there"). | 0a, then 0a′ | the review's `fact`, `wide` and cross-module `L.fact` probes report UNPROVED or the conditional verdict of D1, naming "unbounded Int"; the `collatz` `alloc <= 0` line no longer prints without the same note |
| **G1** committed bounds persist | Record a cost-model version in a commit (F6) so a model fix invalidates stored bounds | 0e | a version committed under model N is re-attested or refused under N+1; the `fact` example's PROVEN cannot survive a pin |
| **G2** deep `==` at one op | Price `==`/`!=` by operand type: scalars one op (`Int` per G1), `String` by `len` (as `strcat` already is), structured values ω until a size lemma exists | 0a | `eql` is UNPROVED; a `String` `==` and `<` are priced consistently (today `eq` is 1 and `strCompare` is ω) |
| **G3** `PROVEN` against a placeholder | In `Compiler/Compile/Cost.hs` print `ESTIMATE (placeholder ns_per_op)` when the manifest has no hardware identity and qualification state; `PROVEN` is reserved for cycle judgements from a target manifest (section 5). Add an unqualified `fprisc-48` `.fprt` stub. | 0b | `bound_pipeline_direct.fpr` with `host.fprt` no longer prints `PROVEN within budget` |
| **G4** Sol ignores `\| work` | Warn (D6) when a `profile sol.` program declares `\| work`/`alloc`/`live`. Later the shared checker runs for abstract ops only; Sol has no cycle model and its VM ticks fuel only at function entry (`sol-vm/Sol/Bytecode.hs`, "Fuel contract"). | 0b (warn), 3 (check) | the review's `inc` probe prints the warning; my grep finds no `.fpr` file in the tree that has both `profile sol` and a declared bound, so a refusal later breaks no in-tree program |
| **G5** source cost, not emitted code | Price cycles from the final RV32 stream (section 5.3), never from the source AST. `--no-inline`/`FPR_NO_INLINE=1` must change the cycle report when it changes the stream. Keep ops as the source contract and say in the report that ops are pre-lowering. | 1b | the review's `f x = add1 (add1 (add1 x))` gives different cycle bounds with and without inlining |
| **G6** traps | Implement V1 semantics §7 rules 2 and 3 once "bounded unit" is defined (D3). Cost an inserted check as its compare and branch; exclude the trap path with a named assumption (section 5.7) and list the reachable trap sites in the report. Treat `div` and `shift` alike (below). | 0c (rule 2), 1 (rule 3 + listing) | `1 / 0` is refused; a bounded unit with an unproved divisor is refused; `d` above lists "1 reachable trap site: division by zero" |
| **G6** blame text on the costed path | Move blame-message construction off the costed path so a runtime refinement check costs its comparison (`needPos` is ω today) | 0d | `caller n = needPos n` derives a constant |
| **G7** opaque primitives | Fill the abstract table: `Vector.*` (copy cost from `runtime/vec.c`), `Vector.Lin.*`, Int bit ops, persistent-Map hooks, `Bytes.slice`. For **cycles**, helpers are C compiled by the cross toolchain, so they are priced from the linked image, not a table (Phase 3). Until then a call to an unpriced helper is ω in cycles. | 0d (ops), 3 (cycles) | the review's section 3 G7 table has no ω for the listed primitives in ops; no cycle bound is printed over an unpriced helper |
| **G9** allocator, ARC, GC, blocking | A function judged in cycles refuses reachable ω, `sendFrozen` (ARC amendment A5 already says Builtin and WCET units refuse it) and allocator slow paths with named diagnostics | 3 | a `sendFrozen` caller declared with a cycle budget is refused with the A5 reason |
| **G10** gates | `fpr commit` and `fpr publish` run the same judgement when a target manifest is given and record its hash and the model version | 3 | a commit with an OVER cycle budget is refused; the record names the manifest hash |
| **G11** unit prices uncalibrated | Not fixed in ops (flat per node stays; D-note below). In cycles each instruction has its manifest class, so there is no weighting question. | n/a | none needed |

**Traps on this core, concretely.** The manifest's `divide` class is `DIV`,
`DIVU`, `REM` and `REMU` "for every operand": 33 divider clocks, same cycles
for a zero divisor and for signed overflow, and its `cycle_model.independent_of`
lists `operand values`, `branch outcome` and `previous instructions`. The
hardware never traps on `DIV` or a shift (RISC-V defines both results). So
"division by zero" and "shift count out of range" are traps the **compiler**
makes with a compare and branch (V1 semantics §7: `[ERR] reason` then
`PANIC`). Both therefore cost the same way: the check is ordinary
compare-and-branch cycles, and the panic path is outside the bound by an
explicit assumption. Today the two are not treated alike: a shift count is a
compile-time obligation (`Precond.hs` `builtinPres`, line 593) and `/` is
analysed and reported but falls back to the runtime trap (`Precond.hs` 35 to
39, 1194). Whether the emitted RV32 code really has a compare before `div` is
**not probed**; Phase 1 checks it on the stream.

## 5. The target timing manifest contract (`schema_version: 1`)

### 5.1 What fprisc reads

The two committed files at hdl `1657b43e` are the contract. Top-level keys, in
order: `schema_version`, `generated_by`, `target`, `architecture`,
`memory_regions`, `cycle_model`, `instruction_classes`, `dynamic_stalls`.

| Key | Content used | Used for |
| --- | --- | --- |
| `target` | `isa` (`rv32imac_zicntr`), `core`, `board`, `board_module`, `scale`, `clock_hz`, `cycle_period_ns_fraction` | identity in every report; the ns conversion; refusing a manifest whose ISA the build target does not match |
| `architecture` | `pipelined`, `cache`, `branch_predictor`, `timing_anomalies` all `false`; `outstanding_bus_requests` 1; `bus_masters` 1; `interrupts` `false`; `cycle_counter` `mcycle`; `retired_counter` `minstret` | the soundness precondition of the additive model: **refuse** any manifest where a flag that makes costs non-additive is true (`pipelined`, `cache`, `branch_predictor`, `timing_anomalies`, `bus_masters` > 1, `outstanding_bus_requests` > 1); print `interrupts: false` as an assumption |
| `memory_regions` | `name`, `base`, `size`, `read`/`write`/`execute`, `read_cycles`, `write_cycles` (null where unwritable), `refresh_stalls` | placing an address (5.4); which accesses count as SDRAM transactions |
| `cycle_model` | `formula`, `forms`, `fetch_transactions` (compressed 1, aligned_32 1, unaligned_32 2), `decode` 1, `execute` 1, `retire` 1, `divide_cycles` 33, `mcycle_delta`, `independent_of` | the loader **recomputes** every class row from the formula and refuses the file if a row disagrees (an internal consistency check, not a second model); `mcycle_delta` is the harness's window rule (section 6) |
| `instruction_classes` | 12 classes: `integer`, `multiply`, `counter_read`, `branch`, `jump`, `divide`, `load`, `store`, `load_reserved`, `store_conditional`, `store_conditional_failed`, `amo`; each with `mnemonics`, `compressed_mnemonics`, `data_reads`, `data_writes`, `divide_cycles`, `data_regions` and one row per (code region, data region) with `compressed`, `aligned_32`, `unaligned_32` (null = no such encoding) | the per-instruction cost table |
| `dynamic_stalls.sdram_refresh` | `regions` (`sdram`), `interval_cycles` (270 at 27 MHz, 540 at 54), `max_stall_cycles` (6, 10), `stalls_per_refresh` 1, and the window formulas as strings | the refresh term (5.5) |

Values that differ between the two files (everything else in the contract is
identical): the SDRAM transaction is 7 clocks at 27 MHz and 8 at 54;
BRAM/status is 2 at both; `scale` 1 and 2; and the derived rows follow
(for example an ALU-class instruction from SDRAM, 16-bit or aligned: 10 and 11;
unaligned: 17 and 19; `LW` SDRAM to SDRAM, aligned: 17 and 19; `DIV` from BRAM,
aligned: 38 at both; from SDRAM, aligned: 43 and 44).

### 5.2 Loader rules (Phase 1a)

The loader is strict, because the manifest is the root of the argument:

- Refuse `schema_version` other than 1 (a later version is a new contract and a
  new loader), unknown top-level keys, a missing key, and a duplicate class,
  region or mnemonic.
- Refuse a `cycle_period_ns_fraction` that is not a positive pair of integers.
- Refuse overlapping regions, a region with `execute: false` named as a code
  region in a row (the `status` region has `execute: false`), and a row that
  names a data region absent from the class's `data_regions`.
- Check each class row against `cycle_model.formula` (5.1). A hand-edited
  number is refused, not trusted.
- Record the manifest's BLAKE3 (`compiler/Blake3.hs` already exists for module
  identity) and print it with the target identity beside every cycle figure,
  the way the `.fprt` reader prints name and assumptions today.
- A mnemonic the stream contains that no class lists (`ecall`, `ebreak`,
  `mret`, `wfi`, `fence.i`, any CSR write or CSR other than the Zicntr reads,
  `c.ebreak`, anything misaligned) is **unmodelled**: the function is ω in
  cycles and a declared cycle bound over it is UNPROVED. The hdl README says
  writes to counters and every other CSR trap with cause 2 and that unmapped
  and misaligned data accesses fault.

The manifest is a new file kind. It is **not** the `.fprt`: the `.fprt`
(`compiler/Manifest.hs`, read via `--manifest=`, `CommandLine.hs` 139) is a
human-signed list of `ns_per_op`, primitive prices, budgets and assumptions,
and its reader rejects unknown keys. The JSON is generated by the hardware
repository and only read here. Budgets and assumptions stay in the `.fprt`;
how the two are joined is D2.

### 5.3 Pricing a lowered stream (Phase 1b)

Input: the final selected RV32 stream per function, the same stream
`Codegen/Bounds.hs` analyses (after placement, frame expansion and pseudo
expansion), not Core. For each instruction:

1. Classify its mnemonic into a manifest class (`addi` to `integer`, `lw` to
   `load`, `beq` to `branch`, and so on; compressed mnemonics through
   `compressed_mnemonics`).
2. Choose its **form**: `compressed`, `aligned_32` or `unaligned_32` (5.4).
3. Choose its **code region** and, for `load`, `store`, `amo`, `lr.w`, `sc.w`, its
   **data region** (5.4).
4. Read the cell `(code, data, form)`. That is the instruction's cycles. Count
   one SDRAM transaction per fetch transaction from SDRAM
   (`fetch_transactions[form]`) and one per data read and write to SDRAM
   (an AMO is two).
5. A conditional branch costs the same taken or not taken (manifest `branch`
   class; `independent_of` includes `branch outcome`), so a branch adds a path
   choice but no extra cycles.
6. `sc.w`: price the successful row (`store_conditional`) unless the failed
   row (`store_conditional_failed`, no bus transaction) is provably the only
   outcome; the successful row is costlier on every row of both files, so the
   max is the sound default. (fprisc's RV32 build avoids atomics, see the
   Makefile comment at line 391; Phase 1 asserts none are emitted unless
   asked.)

A function summary is a pair `(C, n)` of symbolic expressions over the
function's parameters in the existing cost algebra of `compiler/Cost.hs`
(`C`: stall-free cycles; `n`: SDRAM transactions), with ω for anything
opaque. The root applies the refresh term once (5.5). Phase 1 covers functions
whose control flow graph is acyclic and whose callees are analysed; a loop or
recursion is ω until Phase 3, so the first harness (Phase 2) measures
straight-line and branching code only.

### 5.4 Placement, alignment and the safe fallbacks

The cell depends on where code and data sit. The compiler does not know final
addresses at compile time; the linker does. So each fact has three levels:

| Fact | Known when | Conservative fallback |
| --- | --- | --- |
| **Code region** (`bram` or `sdram`) | function placed by section or link script; or read from the linked ELF | `sdram`: it is the larger cell on every class in both files, and it counts SDRAM transactions, which only raises the refresh term |
| **Data region** (`bram`, `status`, `sdram`) | the pointer's provenance is a known object (stack, heap, a placed `.rodata`, the status register) | the largest cell in the row for the code region, which is the `sdram` data cell for a `load` and the only choice for a `store` with a non-`status` target. `bram` is read-only (`write: false`), so a store never needs a BRAM cell. The `status` region is not executable, so no instruction fetch ever uses it |
| **Form** | the instruction's address `pc mod 4` after assembly and linking, with relaxation off or known | `unaligned_32` for any 32-bit instruction whose address parity is not known; `compressed` and `aligned_32` cannot exceed it in any row in either file |

Rules that make the fallbacks sound together:

- Each cell is monotone: moving any fact to its fallback never lowers `C` or
  `n`. The refresh term is monotone in both (5.5). So any mix of known and
  unknown facts is sound, and **exactness requires the linked image**.
- All mutable data is SDRAM on this board (BRAM is read-only, `status` is one
  word). The stack, heap and every `store` target are SDRAM. Read-only data
  may be BRAM or SDRAM depending on the link script; with no placement
  information a read is priced as SDRAM.
- `pc mod 4 == 2` is the only case with a second fetch. An RVC-enabled build
  (`BUILTIN_RVC=1`, `-march=rv32imc...`) mixes 16- and 32-bit instructions, so
  parity depends on everything before the instruction in the section, and
  linker relaxation (the hdl test links with `--no-relax`) can move it. Phase 1
  prices `unaligned_32` for every 32-bit instruction in a compressed build;
  Phase 3 adds a "placed" mode that reads the addresses from the linked ELF
  and recomputes with exact forms, and refuses if the image's code differs
  from the analysed stream (roadmap T3: "check the linked executable against
  the analyzed stream").
- Data accesses are assumed naturally aligned: the core faults on a misaligned
  data access (hdl README, upstream misaligned-data test), and a fault is not
  in the bound. Phase 1 asserts that the emitted stream only uses naturally
  aligned accesses (**not probed**).
- An address that a pointer can take in more than one region is priced as the
  max over those regions; an address that might fall outside every region is a
  fault, hence unmodelled (ω).

### 5.5 The refresh term

For SDRAM-touching windows the manifest gives (verbatim from the files):
`refreshes_in_window(N) = ceil((N + max_stall_cycles - 1) / interval_cycles)`,
`window_stall_bound(N) = min(sdram_transactions, refreshes_in_window(N)) *
max_stall_cycles`, and `wcet_bound` = the least `T` with `T = C +
window_stall_bound(T)`, iterating from `T = C`. fprisc implements exactly that:

```
T0 = C
Tk+1 = C + min(n, ceil((Tk + max_stall - 1) / interval)) * max_stall
stop when Tk+1 == Tk
```

Properties the implementation relies on and tests (they follow from the
formula, not from new hardware claims):

- The map is monotone in `T`, in `C` and in `n`, and its stall term is at most
  `n * max_stall`, so the iteration from `C` is non-decreasing, bounded and
  stops. A symbolic `C` or `n` is evaluated once the parameters are bound
  (a parametric result is a function, not a closed form; the report prints it
  as the pair).
- Summaries compose as pairs `(C, n)`, and the fixed point is taken once at
  the root. Taking `T` per callee and adding is also sound (a per-piece
  ceiling is never smaller than the ceiling of the sum) but looser; it is the
  fallback when only `T` is available (for example a summary imported from a
  committed version).
- `C` and `n` maximised on different paths are both upper bounds for the
  worst-case path, and `T` is monotone, so taking the max of each separately
  is sound but may be loose. A joint objective is a Phase 3 tightening.
- Only `regions: ["sdram"]` stall; a window with `n = 0` has `T = C` exactly.

### 5.6 Cycles to nanoseconds

`ns = T * num / den` with `[num, den] = cycle_period_ns_fraction`, as an exact
rational; budgets from the `.fprt` (`budget main 5ms`) are rationals already
(`parseDuration`). A cycle judgement is `PROVEN` only when `T * num / den <=
budget` is shown for a `T` that has no ω in it.

### 5.7 Assumptions the report prints

Every cycle figure is printed with the target identity, the manifest hash and
these assumptions, each of which is part of the claim and none of which the
compiler checks:

- interrupts are off or never taken in the window (manifest `interrupts:
  false`);
- one hart, one bus master, nothing else on the SDRAM controller;
- no trap occurs in the window: the bound covers non-trapping executions and
  lists reachable trap sites (G6);
- the image runs from the regions the stream was priced for (or the fallbacks);
- `mcycle` is not written (the counters are read-only, 32-bit; a window shorter
  than 2^32 cycles, about 159 s at 27 MHz and 80 s at 54 MHz, is read with
  `mcycle` alone).

### 5.8 What hdl #4 measured (the evidence this contract rests on)

From the PR description and the board README, on the CXXRTL board model at
both clocks:

- Every class, form and data region the manifest lists was timed between two
  `csrr mcycle` reads, four repeats, from BRAM and from SDRAM: 254 cases and
  1,016 windows per clock, plus `DIV`/`REM` corner cases (division by zero,
  signed overflow). Windows that touch no SDRAM matched the manifest
  **exactly**. Windows that touch SDRAM: the fastest repeat matched exactly,
  and no repeat exceeded it by more than one refresh stall.
- Three loops against the stall-free sum and the refresh-aware bound:

| Loop | Clock | Measured | Stall-free | Bound | Bound over measured |
| --- | --- | --- | --- | --- | --- |
| BRAM code, BRAM and status data | 27 and 54 MHz | 27,605 | 27,605 | 27,605 | 0 (exact) |
| BRAM code, SDRAM data | 27 MHz | 103,507 | 103,507 | 105,865 | 2.3% |
| BRAM code, SDRAM data | 54 MHz | 110,451 | 109,507 | 111,577 | 1.0% |
| SDRAM code and data | 27 MHz | 226,348 | 223,210 | 228,286 | 0.86% |
| SDRAM code and data | 54 MHz | 247,896 | 244,811 | 249,431 | 0.62% |

Two consequences for this work. Local memory is exact, so for code and data in
BRAM and the status register the bound should equal the measurement and a
mismatch is a bug in fprisc. And the bound is safe but looser where SDRAM is
touched sparsely: at 27 MHz the BRAM-code / SDRAM-data loop saw **zero**
refresh stalls (a refresh can land in an idle gap between SDRAM requests, so
its stall is hidden), while the bound charged `ceil((T+5)/270)` of them. That
looseness is intended; tightening it needs a model of when refreshes can land,
which the manifest does not give and this work does not invent.

## 6. The end-to-end `mcycle` verification loop (Phase 2)

Purpose: no cycle bound ships unless a board model cannot contradict it.

**Window rule.** The manifest's `cycle_model.mcycle_delta`: "`csrr` reads
`mcycle` in its execute clock, so two reads differ by the cycles of every
instruction after the first read, the second read included." So for the
bracket `t0 = csrr mcycle; <body>; t1 = csrr mcycle`, `t1 - t0` is the cycles of
the body instructions **plus the second `csrr`** and **excludes the first**.
The predicted figure for a window is the priced cost of exactly that
instruction set, with the refresh fixed point applied to it. A harness that
predicts the body alone is off by one `counter_read` (5 cycles from BRAM).

**Flow.**

1. *Select.* A list of functions with a declared `| work` (so the abstract
   contract is checked beside the cycle bound) in `tests/wcet/*.fpr`, each with
   a set of argument values and a `profile builtin` build for `--target=rv32`.
2. *Compile and link.* `make bare-metal-builtin` style build with a board
   link script for the hdl map (BRAM boot stub at 0, image in SDRAM at
   `0x80000000`), fprisc code built as the Makefile does (`rv32imc_zicsr_zifencei`, soft
   `rv32im` libgcc, so no atomic is emitted), the bracket assembled with
   `-march=rv32imac` as hdl's own test does, no linker relaxation, and a hand-written assembly bracket
   (`csrr t0, mcycle; jal f; csrr t1, mcycle; sub; store`). The machine ABI's
   `fpr_machine_csr_read` (`machine/builtin/machine.h`) is not used: it is a C
   call that dispatches on the CSR number, so it adds an unmodelled window.
3. *Predict.* From the compiler's stream (placement-blind, section 5.4
   fallbacks) and, in "placed" mode, from the linked ELF (exact forms and
   regions). Both use the loader of 5.2 on the manifest of the target clock.
4. *Run.* On the CXXRTL board model of `hdl` (the `wcet-sim` harness already
   preloads SDRAM from a binary and prints the stored `mcycle` deltas), at
   **27 MHz and 54 MHz**, for every argument set, with at least the four
   repeats hdl uses so different refresh phases are sampled. Inputs include
   the adversarial ones for the function's worst case.
5. *Assert.* `measured <= predicted` for every run, both modes. Exact equality
   is additionally required for code and data placed in BRAM/status only
   (section 5.8). Any `measured > predicted` fails the build and is a model
   bug until shown otherwise.
6. *Track tightness.* Write `predicted`, `measured_max` and the ratio per
   function and clock to a `bench/wcet-tightness.tsv` (the `bench/` idiom of
   `decline-census.tsv`). A ratio drifting upward is reviewed, not a failure.
7. *Negative tests.* A deliberately undercounted manifest (every SDRAM cell
   minus one; refresh stall zero) must make step 5 fail, so the harness is
   shown able to fail (roadmap T2: "deliberate model undercounts are
   detected").

**Where it lives and how it runs.** The assertions are about fprisc's
compiler, so `tests/wcet/` is in this repository. The board model comes from
`hdl` (CXXRTL needs OSS CAD Suite and a C++17 compiler; the hdl tests build it
with `fpr` itself), pinned by hdl commit and by manifest hash in a lock file,
and it runs as an opt-in check (`make wcet-board` and a scheduled CI job), not
in the default gate. D10 asks Jack to confirm.

## 7. Phased plan

Every phase is one or more small PRs that merge on their own and leave the
tree green. Sizes are the review's S, M, L.

**Phase 0: stop saying "PROVEN" for things that are not (no manifest).**
Done 24 December ([cost verdicts](2026-12-24-COST-VERDICTS.md)).

- 0a (S, then M): G1 and G2 pricing in `primCostOf`; verdict per D1; the
  census first: run every declared bound in `tests/`, `std/` and `examples/`
  and list how many depend on plain-`Int` arithmetic, because flipping them is
  a visible change. Follow-up 0a′: discharge from interval and refinement
  facts, relative to the target word.
- 0b (S): `ESTIMATE` label for placeholder `ns_per_op` (G3); Sol warning (G4).
- 0c (S): V1 semantics rule 2 (`1 / 0` refused); one trap policy for `/` and
  shifts under D5.
- 0d (M): fill the abstract table (G7 ops), the Map key length, blame text off
  the costed path.
- 0e (M): cost-model version recorded in a commit (G1, G10 first half); D7.

Exit: the review's G1 and G2 probes no longer print an unqualified `PROVEN`;
nothing else about codegen changes. This is the only phase worth landing
before 1.0-rel.

**Phase 1: manifest, cycle pricing, refresh (compiler only, no board).**

- 1a (M): JSON reader (D8), schema-1 loader and its refusals (5.2),
  `--target-manifest` (D2), identity and hash in reports. Golden test with the
  two hdl files copied under `tests/wcet/manifests/` with their hdl commit and
  BLAKE3, and one refusal test per rule.
- 1b (L): classify and price the final RV32 stream (5.3), the placement-blind
  fallbacks (5.4), acyclic functions and acyclic call graphs, ω for the rest;
  trap-site listing; asserts no atomics or unmodelled mnemonic.
- 1c (S): the refresh fixed point and ns conversion (5.5, 5.6), reports in
  `--cost` output and the editor.

Exit: `fpr build --target=rv32 --profile=builtin --target-manifest=...` prints
a cycle bound and its assumptions for an acyclic function, and prints ω rather
than a number for anything it cannot price.

**Phase 2: the `mcycle` loop (6).** 2a: link script, boot stub, assembly
bracket and the `wcet-sim` driver (M). 2b: predicted-vs-measured assertions at
both clocks, tightness table, negative tests (M). Exit: every Phase 1 function
in `tests/wcet/` has `measured <= predicted` at 27 and 54 MHz, equality for
local-memory placement, and the undercount negative test fails as it should.

**Phase 3: widen and tighten.**

- 3a (L): loops and recursion: carry `Cost.hs`'s verified measures and loop
  facts to the final control-flow back edges (roadmap T3's mapping, refusing if
  a mapping is invalidated), then IPET or the structured equivalent.
- 3b (M): "placed" mode from the linked ELF (exact forms and regions) and the
  image-versus-stream check.
- 3c (L): runtime helpers priced from the linked image (`ccalls` from
  `Codegen/Bounds.hs` stop being unbounded), bump-allocation fast path
  ([inline bump alloc](2026-11-03-INLINE-BUMP-ALLOC.md)), refusal of
  `sendFrozen` and slow paths (G9).
- 3d (M): `fpr commit` and `fpr publish` run the judgement and record the
  manifest hash (G10).
- 3e (M): Sol: shared abstract-op checker behind the V1 decision on whether Sol
  is inside the promise (D6).
- 3f (M): joint `(C, n)` objective to tighten the refresh term.

## 8. Decisions for Jack

Each has a recommendation. Phase 0 follows those of D1 and D3 to D7; the rest are
open.

**D1. Verdict for plain-`Int` arithmetic under a declared bound (Phase 0a).**
(a) UNPROVED, refused, "unbounded Int" (what the review's F1 and the core spec
§1.2 say for bounded units). (b) A new verdict `CONDITIONAL` meaning "proved if
every `Int` stays small", printed with the assumption, accepted by `fpr build`,
refused by `fpr commit` and by every cycle judgement. (c) Assume small, as
today. *Recommend (b) for `| work` in 0a (it removes the false PROVEN without
breaking every existing bound before the census says how many there are),
(a) for anything judged in cycles, and never (c).*

**D2. How the target is named.** (a) `--target-manifest=FILE.json` beside the
existing `--manifest=FILE.fprt`, and a `target_timing blake3:...` key in the
`.fprt` that must match the JSON's hash, so the signed assumptions file pins
the hardware model. (b) Folded into `fpr.toml` project config. (c) One flag
that sniffs the file kind. *Recommend (a); (b) later when a project can name a
target.* The flag and key names are mine, not decided.

**D3. What is a "bounded unit"?** V1 semantics §7 and core spec §1.2 both need
it and it has no definition. (a) Any function with a declared bound, which
breaks existing bounded-Int code. (b) A function a `.fprt` `budget` or a
target manifest judges. (c) An explicit marker. *Recommend (b) for this work:
the unit exists exactly when a cycle or time budget is asked of it, which
needs no new syntax and gives rules 2 and 3 an enforcement point. (c) is the
long-term answer and is a language decision for 1.x.*

**D4. `==` on non-scalars (review Q2).** Refuse in judged functions, or price
by length. *Recommend pricing `String` by length and structured values as ω
(refused when judged), and revisiting once a size algebra exists.*

**D5. Trap policy (review Q3).** *Recommend:* a trap is outside the bound by
a stated assumption, the report lists reachable trap sites, rules 2 and 3
apply to judged functions, and `/`, `%` and shifts are treated alike (both are
compiler-made checks on RV32, section 4). The alternative is a manifest key for
a trap-handler cost; the board's panic path is a UART loop, so I do not see a
bound there.

**D6. Sol (review Q4).** Is Sol inside the WCET promise? The goal amendment
says 1.x. *Recommend: warn in 0.23, refuse a declared bound in `profile sol`
once the shared checker exists (3e), and say plainly that Sol has no cycle
model.*

**D7. Cost-model version in a commit (review Q6).** Does the version enter the
module hash ([BLAKE3 module hash](2026-12-09-BLAKE3-MODULE-HASH.md)), which
changes every pin when the model changes, or a side record that makes callers
re-attest? *Recommend the side record (no hash churn), with `fpr commit`
refusing to compose on a record from an older model.*

**D8. JSON reader.** Hand-written reader in `compiler/` (about 100 lines, no
new dependency, in keeping with `Blake3.hs` being in-tree) or add `aeson` to
`fp-risc.cabal`. *Recommend in-tree: the toolchain is distributed as signed
archives and a dependency costs a re-qualification of the build.*

**D9. Is the hdl core the first cycle target, or a detour?** The roadmap's T1
to T4 name cached-SDRAM simple-risc `fprisc-48`. The hdl core has no cache and
a different bus. *Recommend: adopt it as the first qualified target (it is
the one a sound model can be small and exact for, and it exercises every
piece of 5 and 6), and keep `fprisc-48` as the later reference target, with
the manifest `target.core` and `board` making the distinction explicit.*

**D10. Where the harness lives and how often it runs.** *Recommend `tests/wcet/`
here, a pinned `hdl` commit and manifest hash, and an opt-in `make wcet-board`
plus a scheduled CI job.* The alternative is the harness in `hdl` with a
pinned fprisc release; it would put compiler assertions in the hardware repo.

**D11. A source-level cycle contract.** Should a function ever declare
`| cycles <= N` in source? *Recommend not in this series: `| work` stays the
portable contract and cycles/time budgets live in the target's `.fprt`
(`budget main 5ms`), so one source builds for several targets. Revisit if
a project pins a single target.*

**D12. Opaque helpers in cycles before Phase 3.** Until helpers are priced
from the linked image, should a judged function that calls one be refused, or
priced with a user-supplied per-helper cycle count in the `.fprt`
(`primitive`-style)? *Recommend refuse: a supplied number is an unchecked
claim and the point of this work is that `mcycle` checks every number.*

## 9. Method

- Repository state: fresh clone of `hyperswine/fprisc`, `origin/main` `8ef6613f`.
  Review file and the code it cites re-read at that commit; each file, function
  and line number above was checked against it by `grep`/`sed` (`primCostOf`
  345, `recursiveGroup` 437, `allocFree` 470, `costLimit` 88 in
  `compiler/Cost.hs`; `OEqVal` 231 and 367, `OArithVal` 357, `OBitVal` 363,
  `OCmpVal` 366 in `compiler/Codegen/IR.hs`; `readManifest` and the `.fprt`
  keys in `compiler/Manifest.hs`; `oManifest` in `CommandLine.hs` 48 and 139;
  `costInput` and `callbackMode` in `Compile.hs` 703 and 704).
- Probes: the five in section 3, run with `fpr 0.23.0-dev` built from
  `8ef6613f` (`fpr build --cost X.fpr`, `fpr run` for Sol), scratch files not
  committed.
- Manifest facts: read from the two JSON files and the board README at hdl
  `1657b43e`, the tables checked by a script that re-derived each `integer`,
  `divide` and `load` cell from `cycle_model.formula` (for example BRAM
  integer: 1·2 + 1 + 1 + 1 = 5; unaligned: 2·2 + 3 = 7; SDRAM aligned divide:
  7 + 3 + 33 = 43 at 27 MHz). The empirical table is quoted from the hdl #4
  description; I did not re-run the hdl tests.
- **Not probed:** RV32 emission of the division and shift checks, whether the
  RV32 stream ever contains an atomic or an unaligned data access, what
  `I32.toInt` does on RV32 at the 31-bit boundary, the census of existing
  bounds that G1 would flip, and any cycle behaviour of the runtime helpers.
