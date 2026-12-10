# WCET review: what the cost analysis proves today (10 December 2026)

Kind: review. Read-only: no compiler or runtime code changed. Every observed
output below was produced on 10 December 2026 (AEDT, UTC+11) with `fpr 0.19.0-dev`
built from `origin/main` at `6ceab020` (merge of #188, 9 December 2026 23:44 AEDT).
Anything not run is marked **not probed**. Numbers are quoted from tool output
or from the code; none is an estimate.

## 1. Verdict

No: the WCET does not yet make sense as a worst-case execution time. It is a
symbolic **resource-accounting** system: an upper bound, in the function's own
parameters, on *abstract operations* and *requested allocation bytes*. It has
no cycle or time model, and it is not a sound upper bound even in its own
units, because it prices some operations at one op and zero bytes that the
runtime can execute in unbounded time and allocation (arbitrary-precision
`Int` arithmetic and deep structural `==`). It also reports `PROVEN` for time
against a placeholder `ns_per_op`, and Sol programs ignore `| work` entirely.

This confirms the 30 November
[gap report](2026-11-30-ORIGINAL-FEATURES-GAP-REPORT.md) and the 7 November
[roadmap](2026-11-07-RESOURCE-CONTRACTS-WCET-AND-QOS-ROADMAP.md) baseline table,
and adds findings the earlier documents do not have: G1, G2, G4 and G5 are
unsound or silent, not just incomplete. What is honest
and works is in section 4; it is a good base.

## 2. What it computes

- **Unit.** `compiler/Cost.hs` (`costE`) gives each Core construct one abstract
  op: a call, an `if`, a tag test, a projection, a constructor cell, and each
  primitive in `primCostOf` (arithmetic and comparison, `I32.*` and `I64.*`,
  `chr`, `strlen`, `charAt`, `nodeGet`/`nodeSet`, `error`, `drop`; `keep` is 0).
  A call also adds the callee's equation. `alloc` is bytes *requested*
  (constructor cell = 8 + 8 per field); `live` assumes a pool where nothing is
  freed before a boundary, except inside `Sys.arena` and `Sys.loop` steps.
- **Where costs come from.** `primCostOf` is a hand-written table read off the
  runtime's source, not measured. Strings (`strcat`, `substr`), the
  MapLin/FixedMap family (`mapLinCost`), `sortListWith` (62·n comparisons),
  `Sys.arena` and `Sys.loop` have dedicated rules. Anything else applied is
  the opaque term `ω(name)`.
- **Recursion.** A group with a verified `measure` and at most one recursive
  call per path costs (measure/step + 1) × the largest per-call body
  (`recursiveGroup`, `linearCalls`). A changing accumulator makes the body
  opaque (`varying-recursive-parameter`) unless the exit-split rule applies.
  Unmeasured or branching recursion is `ω(f)`. Equations over 4096 nodes
  (`costLimit`) become `ω(f)`. Higher-order calls are `work f` symbols until
  the caller supplies the argument; unknown callees and lambdas are ω.
- **What it is run over.** `Compile.hs` computes `costInput` from the
  specialised program with `PreserveCallbacks` and region placement, not
  from the code the backend emits (`callbackMode` may be `SpecializeCallbacks`).
- **Time.** `compiler/Manifest.hs` reads one `ns_per_op`, optional primitive
  prices and budgets from a file someone signs. The only manifests in the repo
  are `tests/manifests/host*.fprt`, whose own comment says "placeholder
  figures". `fpr commit` and `fpr publish` do not read a manifest (only
  `Compile.hs` does, via `--manifest=`).
- **Machine side.** `compiler/Codegen/Bounds.hs` (`native-insns-v1`) is a
  separate metric: the maximum instructions between safepoints in the final
  stream, with C calls counted apart (`ccalls`) and unbounded. It is not
  combined with `Cost.hs` and is not cycles.
- **simple-risc.** At `origin/main` `7a54f77` (29 November 2026) the repo has no
  per-instruction worst-case cycle table. Its docs hold measured or average
  figures (for example "25.7 CPU clocks" per refill through the old bridge,
  71% of CPU clocks held, on the classifier workload), static-timing slack in
  ns, and an abstract Maude cache model that says it makes "no RTL refinement
  proof or physical timing claim".

## 3. Gaps, ranked

"Unsound" below means: the tool prints `PROVEN` or a finite bound that a
real execution can exceed. "Unusable" means: honest ω, so no useful bound.

### G1. `Int` is exact and unbounded, but `+ - * / %` cost 1 op and 0 bytes (unsound)

`primCostOf` lists `+ - * / %` and the comparisons as `unit` (work 1, alloc 0).
The v1 core spec makes `Int` exact: small values are tagged, big ones are heap
bignums (`T_BIGINT`, `runtime/fpr.h`). The cost pass never consults operand
bounds. The same unit price is given to `I64.toInt` and `I32/I64.truncN`,
whose argument or result can be a bignum.

```
fact : (n : Int | measure n) -> Int -> Int | work fact <= 5 * max 0 n + 5 | alloc fact <= 0 .
fact n acc | n <= 0 = acc.
fact n acc = fact (n - 1) (acc * n).
main = print (fact 40 1).
```

Observed: build exit 0; `fact: declared work <= 5·max(0, n) + 5 derived
5·(max(0, n) + 1) PROVEN` and `fact: declared alloc <= 0 derived 0 PROVEN`.
Running it prints `815915283247897734345611269596115894272000000000`, a value
that cannot be a tagged immediate.

```
wide : I64 -> Int | work wide <= 3 | alloc wide <= 0 .
wide x = I64.toInt x.
main = print (wide (I64.truncN 9223372036854775807)).
```

Observed: `wide: declared alloc <= 0 derived 0 PROVEN`; the program prints
`9223372036854775807` (above the 63-bit tagged range stated in the spec).

It composes across modules and into immutable commits. With the first
example as `lib3.fpr`, `fpr commit lib3.fpr` answers `committed
lib3.v1.0#b3:c52378e2…` (exit 0), and a program that `use`s that pin and
declares `g n = L.fact n 1` with `alloc g <= 0` gets `g: declared alloc <= 0
derived 0 PROVEN` and prints the same 48-digit value. An unmeasured loop is
worse: `collatz` reports `alloc <= 0 bytes` (and `work <= ω(collatz)`) because
a group whose bodies allocate nothing is given alloc 0 "however often it runs"
(`recursiveGroup`, `allocFree`).

Files: `compiler/Cost.hs` `primCostOf` (line 345), `recursiveGroup` (437);
`docs/2026-11-19-V1-CORE-SPEC.md` (Int row, "exact integer").

### G2. Deep structural `==` is priced at one op (unsound)

`==` and `!=` are in the `unit` list. The backend lowers value equality to
`OEqVal`, documented in `compiler/Codegen/IR.hs` (line 231) as "deep
structural equality", and classed `RuntimeCall` (line 367: "the C primitive
unless both are tagged Ints").

```
eql : List Int -> List Int -> Bool | work eql <= 2 | alloc eql <= 0 .
eql a b = a == b.
```

Observed: `eql work <= 1`, `alloc <= 0 bytes`, `declared work <= 2 derived 1
PROVEN`. The same shape with `String` gives `eq work <= 1` PROVEN, while
`a < b` on strings is `ω(strCompare)` UNPROVED, so the two comparisons of
one type are priced inconsistently. I did not time the runtime comparison; the
unsoundness is from the code's own description of the operation.

### G3. Time is "PROVEN" against a placeholder, and there is no cycle model

`fpr build --manifest=tests/manifests/host.fprt tests/cases/bound_pipeline_direct.fpr`
prints `target host-test: … the development host; placeholder figures; 1.3 ns/op`
and `main work 2257 ops → 2.93 µs PROVEN within budget 5 µs`. With
`host-tight.fprt` it prints `OVER budget 1 µs`. The result is ops × a constant;
`PROVEN` here means "arithmetic on an unmeasured constant".

There is no per-operation cycle weight (a call, an allocation, a divide, a
cache miss are all weighted alike), no IPET, no cache model, no bound on C
runtime helpers (`ccalls` are counted, not bounded), no simple-risc target manifest (the roadmap names the `fprisc-48` preset),
and no board job comparing `mcycle` with a bound. Roadmap T1–T4 are all open.
Any cycle figure built from simple-risc today would be an average or
measured one (section 2), not a worst case.

Files: `compiler/Manifest.hs`, `compiler/Compile.hs` (`runCostAnalysis`),
`compiler/Codegen/Bounds.hs`.

### G4. Sol ignores `| work` (unsound by omission)

```
profile sol.
inc : Int -> Int | work inc <= 1 .
inc n = n + 1 + 1 + 1.
main = print (inc 1).
```

Observed: `fpr run` prints `4` and exits 0 (also with `--cost`). The same
function without the `profile sol.` line, built natively, is refused:
`inc: declared work <= 1 derived 3 OVER (constant: derived 3, declared 1)`.
`fpr build` on the Sol-profile file says "a sol program runs on the VM … it is
not built into an executable", so the check is never reached. The VM only
ticks fuel at function entry (`sol-vm/Sol/Bytecode.hs` "Fuel contract"), and
`sol-vm/Sol/VM/Actors.hs` says "no WCET". (I did not test `fpr sol` with a
`.sol` script.)

### G5. The source cost is not tied to the code that runs

Cost is computed before inlining and backend lowering. With `FPR_NO_INLINE=1`
(`oNoInline`, "debugging, WCET comparison") the cost report for an eight-function
program is byte-identical to the default one, while the emitted code differs:
`typed-ir-backend: native 17/17 functions` against `19/19`, and for
`f x = add1 (add1 (add1 x))` (source `work <= 6` in both) `native-insns-v1
segmax=20 exittail=13 ccalls=4` against `segmax=20 exittail=0 ccalls=1`.
Those are x64 numbers (the default target here), not RV32. The roadmap already
says "a source work bound cannot certify machine costs introduced by
lowering"; nothing yet checks it (T3). **Not probed:** TRMC, fusion and region
placement individually.

### G6. Traps and runtime checks: free when they fire, and they poison bounds when they might

- **Division by zero.** `d a b = a / b` with `work d <= 3 | alloc d <= 0`
  compiles: `d: declared work <= 3 derived 1 PROVEN` ("9 builtin traps"). It
  needs no proof of `b /= 0`. At run time `d 7 (6 - 6)` prints
  `[ERR] division by zero` then `*** FPRISC PANIC [actor 0]: division by zero ***`
  and exits 1. The panic path is not costed. By contrast a shift whose count is
  not proved is refused at compile time: `sh: I64.shl requires (k >= 0 and k < 64,
  given n), which is not proved here`. The two builtin preconditions follow
  different policies.
- **Runtime-checked refinement.** `caller n = needPos n` with `Pos = Refine (n : Int | n > 0)`
  (and the same for a refined constructor field, `mk n = W n`) is `UNPROVED`:
  `derived 2·ω(?len) + ω(str) + 74` against `needPos work <= 1`. The blame
  message (`str`, `?len`) is built inside the costed path, so any declared bound
  over a function that can fail a refinement is unusable even though the
  message is only built on failure. `error "negative {n}"` shows the same
  (`ω(?len) + ω(str) + 15`), while a literal `error "negative"` is just one more op (`h work <= 4`).
- **`CErr` arms cost 0** (`costE`, line 725). Non-exhaustive `case` and
  clauses are compile errors in this build, so this is only reachable from
  lowered preconditions; I found no example where it undercounts.

### G7. Most primitives are opaque, so the always-on target is unreachable for realistic code

Not silent: each prints ω and any declared bound over it is `UNPROVED`.

| Operation | Observed |
| --- | --- |
| `Vector.set`, `Vector.get`, `Vector.len`, `Vector.fromList` | ω; `fill` (a `Vector.set` loop): `work <= (max(0, (-1)·i + n) + 1)·(ω(Vector.set) + 6)`, `alloc <= … ·ω(Vector.set) bytes` |
| `Vector.Lin.new/set/freeze` | ω(`Vector.Lin.new`), ω(`$vec.set.int`), ω(`Vector.Lin.freeze`) |
| `band bor bxor BITSHIFTL BITSHIFTR` (Int bit ops) | ω; `Bytes.crc32`: `ω(bxor) + ω(bytesCrcGo) + 9` |
| `Bytes.len` | costed from its prelude body: `work <= 6` |
| `Bytes.slice 0 4 b` | `ω(?len) + 22` work, `ω(?len) + 80` alloc |
| persistent `Map.insert` | ω(?), ω(BITSHIFTR), ω(band) under a `17·max(…)` term |
| `sendFrozen`, `myself`, `print`, `str` | ω |
| `Sys.loop` | `ω(loop:Sys.loop)`; one step is reported apart (`per scoped step: work <= 3, alloc <= 24 bytes`) |
| `Sys.arena (fn u -> n + 1)` | `work <= 4`, `alloc <= ω(?len) + 72` |

The persistent `Vector.set` copy is the interesting one for scaling: the
number of writes is visible, the per-write copy is not, so the quadratic total
of a write loop has no name in the equation. `std/actor.fpr` `sendSureResult`
is a `Sys.loop` that retries on "mailbox full"; it is ω by construction.
BLAKE3 exists only in the compiler (`compiler/Blake3.hs`, `cbits`) for module
identity; I found no runtime BLAKE3 primitive to cost. **Not probed:** actors
beyond `sendFrozen`/`myself`, effect and IO primitives other than `print`.

### G8. MapLin and FixedMap equations are closed only for one insert on a string-keyed map

`Map.Lin.insert 1 2 m` with a parameter map: `work <= 7·len m + ω(?len) +
2·len m·len m + len m·(ω(?len) + 1) + 28`, `alloc <= 48·len m + 240 bytes`,
`live <= 72·len m + 240 bytes` (`len m` is the slot count). Quadratic in
capacity and charged to every insert (growth included), which is a sound
over-estimate. Gaps: the Int key's length is `ω(?len)` although the comment on
`mapLinCost` says it "costs 1"; a second insert on the first's result gets
`ω(?len)` for its capacity (correctly: the map may have doubled); and an insert
in a `measure`-bounded loop gets `varying-recursive-parameter` atoms for the
capacity, so `ins n i m` has no closed bound.

### G9. Allocator, ARC and GC time, and blocking, are outside the model

Each constructor is one op whatever the allocator path. `alloc` counts bytes
requested, not physical heap geometry (the roadmap says so). `sendFrozen` takes
the runtime's message-lifetime lock (ARC amendment A5), which is why A5 says
Builtin and WCET units refuse it; the compiler has no such refusal (it is only
ω by accident of the table, `snd: declared work <= 5 derived ω(sendFrozen) + 2
UNPROVED`). Safepoints, fuel ticks and descheduling are not in `work`.

### G10. Gates: commit refuses wrong bounds, but nothing gates time or the model

- `fpr commit lib.fpr` (a declared bound the analysis finds OVER): "commit
  refused … nothing was written", exit 1. A bound on `Vector.set`: refused as
  UNPROVED. Good.
- A committed version is immutable, so a bound that was PROVEN under G1 stays
  in the store and is composed on by callers (section G1). The version hash does
  not name the cost-model version, so fixing the model would not re-attest.
- `fpr commit` and `fpr publish` read no manifest, so time budgets are never
  checked at commit or publish. I found no WCET step in
  `.github/workflows/ci.yml` other than `tests/sol-checks/cost.sol` (fixed
  expectations for a few examples), and no "release-modules" path in the tree
  that touches work bounds.

### G11. Minor and unprobed

- Unit prices are not calibrated against each other: `a / b` is 1 op,
  `a % b` is 9 (`m work <= 9`), `Bytes.len` is 6, `String.length` is 1.
- On RV32 the `I64.*` ops, `clz/ctz/popcnt` and multiply/divide are library
  calls or multi-cycle but are one unit each. **Not probed on RV32.**
- `costLimit` (4096 nodes) turns a large equation into ω; this is conservative
  by construction. I could not generate a program past the cap with the
  parameter counts the parser accepted, so **not exercised**.
- Unit cost of `drop` is 1; what the runtime does at `drop` was **not probed**.

## 4. What is honest and works

- **Opaque is explicit.** Every unknown stays visible as ω, and a declared bound
  over any ω is `UNPROVED` and fails the build (`Vector.set`, `Vector.get`,
  `Sys.loop`, `sendFrozen`, `Bytes.crc32`, `str`, `print` all do).
- **Recursion is conservative.** Measured counters scale as expected:
  `sumTo: 6·(max(0, (-1)·i + lim) + 1)`, `fact: 5·(max(0, n) + 1)`,
  `ping/pong` (mutual, bodies of different cost) `11·(max(0, n) + 1)` each.
  A mutual call that does not decrease is refused (`the measure does not
  decrease at the call to pong (delta 0, need <= -1)`); `n / 2` is refused
  (`outside the linear fragment`). Branching recursion (`fib`, a tree `size`)
  is `ω` even with a verified measure; unmeasured (`collatz`) is `ω`;
  growing-string recursion (`rep`) is `varying-recursive-parameter`.
- **Maps.** A second `Map.Lin.insert` does not reuse the original capacity (the map
  may have doubled), so it is ω rather than a too-small bound.
- **Callbacks and polymorphism.** `app f x` is `work f + 1`; passing `idp` gives
  3; `List.map` gives `9·(len xs + 1) + 3`.
- **Declared bounds.** Wrong ones are `OVER` with the offending term;
  free names, signed domains and unproved opacity are refused with reasons
  (asserted in `tests/sol-checks/cost.sol`; I did not rerun those).
  Callers compose on the declared bound. `fpr commit` enforces them.
- **Inlining does not change the numbers** (G5): stable, though not tied to
  the machine.

## 5. Fixes, in dependency order

| # | Fix | Size | Roadmap |
| --- | --- | --- | --- |
| F1 | Price plain-`Int` `+ - * / %`, `I64.toInt`, `I32/I64.truncN` of an `Int` and `parseInt` results as ω(bignum) unless operand intervals bound them (the A1 interval facts), and make a declared bound refuse with "unbounded Int". The G1 examples must flip to UNPROVED. Follow-up: discharge it from intervals. | S, then M | R2 (domains), before any T-step |
| F2 | Price `==`/`!=` by type: scalar unit; String by `len`; structural by size, else ω. | S (String, scalars) to M (structural) | R2/R3 |
| F3 | Do not print `PROVEN` for a time judgement unless the manifest names a hardware identity and a qualification state; print "estimate (placeholder ns_per_op)". Add an explicit unqualified `fprisc-48` manifest stub. | S | T1 |
| F4 | Fill the table: `Vector.*` (copy cost from `runtime/vec.c`), `Vector.Lin.*`, Int bit ops, persistent-Map hooks, Int key length 1. Move blame-message construction off the costed path so a runtime check costs its comparison. Decide one policy for builtin traps (compile-time proof vs runtime panic) and cost the panic path or exclude it explicitly. | M | R3, T1 |
| F5 | Sol: warn or refuse when a `profile sol.` program declares `| work`/`alloc`; then run the shared checker for a VM manifest. | S (warn), M (check) | R4 |
| F6 | WCET unit mode: refuse reachable ω, `sendFrozen` (A5) and allocator slow paths with named diagnostics; carry a model version in the commit so old bounds re-attest. | M | R4, Q1 |
| F7 | T2–T3: RTL-derived worst-case cycle model for the pinned cached-SDRAM RV32 configuration, IPET over the final stream with loop facts carried from `Cost.hs`, bounded C helpers, linked-image check; then T4's board `mcycle` gate. Until then keep source work and machine segments as separate judgements. | L | T1–T4 |

Order: F1, F2, F3 first (small, remove false `PROVEN`); F4 and F6 next (they make
the declared bounds usable and gated); F5 anywhere after F1; F7 last (it needs
F1/F4 to have honest source bounds to carry, and T1's RV32 receipt).

## 6. Open questions for Jack

1. Should an unbounded `Int` in a contract be refused, or accepted under a
   stated manifest assumption ("values fit the tagged range")?
2. Should `==` on non-scalars be refused in WCET units or costed by length?
3. A trap (divide by zero, failed refinement): does it end the turn at no cost,
   or must the manifest carry a trap-handler cost? Division traps at run time
   while shifts are refused at compile time; which is intended?
4. Is Sol inside the WCET promise, or out of scope? G4 is a silent hole either
   way.
5. Keep a flat one unit per Core node, or move to per-class weights (call,
   allocation, multiply, divide) calibrated on simple-risc?
6. Should a committed version record the cost-model version, so a model fix
   invalidates earlier `PROVEN` bounds?
7. Is x64 `native-insns-v1` useful at all as evidence, or should it only be
   reported for the RV32 reference target?

## 7. Method and reproduction

- **Commit and binary.** `origin/main` `6ceab0201932e44c09974e67aafa605b61e94ec5`;
  `fpr 0.19.0-dev` built with GHC 9.8.2 (`make fpr` with
  `~/.ghcup/ghc/9.8.2/bin` on `PATH`; the freeze file needs base 4.19.1).
  Default target x64 Linux.
- **First pass.** My first pass at this review used an existing binary
  (`/workspace/fprisc-pin/fpr`) built from `4f379f66` (commit dated 9 December 2026 09:17 AEDT) because `ghc` was not on `PATH`
  (it was installed under `~/.ghcup`). The diff `4f379f66..origin/main` is 23
  commits; over `compiler/Cost.hs`, `compiler/Resource`, `compiler/Manifest.hs`,
  `compiler/Codegen/Bounds.hs`, `compiler/Safety.hs` and `compiler/Precond.hs` it is
  4 lines: a message wording change in `Precond.hs` and two entries in
  `Safety.hs` `approvedLibraries` (`std/sha.fpr`, `std/termapp.fpr`). I re-ran every
  probe on the main build; the cost sections I compared across the two
  binaries (loops and recursion, the `Vector.set` loop, the Map examples) were
  identical.
- **Probes.** Each example above is complete as written; run
  `fpr build --cost X.fpr -o X.out` (or `fpr run X.fpr` for Sol) with
  `FPR_HOME` at the checkout. Declared bounds are checked on every build;
  `--cost` adds the report. `FPR_NO_INLINE=1` for G5; `fpr commit X.fpr` in a
  scratch directory for G1/G10. Scratch files were not committed.
- **Not probed:** RV32 and RV64 targets, `Sys.loopWith` beyond the report line,
  the 4096-node cap, effects other than `print`, actors beyond `sendFrozen`,
  TRMC and fusion in isolation, and whether `fpr sol script.sol` honours any
  bound.
