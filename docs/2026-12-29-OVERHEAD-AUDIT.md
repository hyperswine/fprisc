# FP-RISC runtime and code generation overhead

**29 December 2026 · Corrected audit, with a measured review**

The original audit used `e3dabbd2`. The review used `1be1ec8d`, which differs
from that baseline only in this document. The scope is execution of generated
programs, the runtime and Sol. Compiler build time is outside the scope.

**Reading the evidence.** The original survey used source inspection and
existing measurements. The Linux cross-check below added Callgrind and QEMU
results. The follow-up review reproduced the official benchmark failure and
inspected two new RV64 assembly probes. The official cost table was
unverified on this revision; pull request 246 repairs the check. Instruction counts, heap growth and elapsed
cycles are different metrics. Priorities below are proposals, not measured
speedups.

**Measured review, later on 29 December.** A third pass measured the
claims that the two earlier passes had only read: #1, #2, #5 to #10 and
parts of the trade-off list. Each section now ends with a note marked
**Measured review**. Where a note disagrees with the text above it, the note
is the later and measured statement. The order of work at the end of the
page is replaced by one that follows the measurements. How the numbers were
taken is in [the last section](#how-the-review-measured).

## P1 implementation check, 30 December 2026

The four P1 changes below are implemented locally. The earlier sections
describe the audit baseline. The new [cost table](../tests/kernel_costs.tsv)
tracks 27 loops. Run `FPR_HOME="$PWD" ./fpr sol tests/sol-checks/kernel-costs.sol`
from the repository root.

These figures are executed instructions per iteration for a one-hart
10,000-step QEMU run, before and after the changes to `ff0224c3`. The isolated
probes use the same inputs on both compilers. Minor instruction differences
in the combined suite come from the surrounding program. Counts include
loop control and accumulation. They are not hardware timings.

| Probe | RV64 before → after | RV32 before → after |
|---|---:|---:|
| Remainder by 64 | 102.0 → 29.4 | 113.1 → 54.5 |
| Floor division by 64 | 74.3 → 30.3 | 67.5 → 49.4 |
| Capture a list | 174.6 → 36.4 | 184.6 → 47.4 |
| Capture a constructor | 179.6 → 42.4 | 194.7 → 57.5 |
| Capture an I64 | 219.5 → 81.4 | 237.6 → 98.4 |
| Recursive helper feeding record state | 228.6 → 62.3 | 161.2 → 161.2 |
| Out-of-order record literal | 95.1 → 39.5 | 90.0 → 44.5 |
| Recursive helper that may return its input | 220.5 → 54.2 | 164.1 → 164.1 |

- Keep literal modulus visible through inlining. Use an exact mask or
  arithmetic shift for positive powers of two. Other nonzero constant
  remainders use a single evaluation of the dividend and exact floor
  arithmetic. RISC-V corrects a truncated quotient by its remainder sign.
  The tests compare with a recursive variable-divisor reference, including
  negative inputs, small-Int boundaries and arbitrary-precision values.
- Specialize callbacks with closed, non-linear, arrow-free local captures.
  Capturing a list of functions still requires the closure. The I64 loop
  includes conversion back to Int.
- Bind helper results at their original argument position before planning
  regions, so private product returns can feed field workers. An unchanged
  non-linear record parameter can supply the private result fields. On RV64
  the recursive helper dropped from 196,640 bytes to 32 bytes over the run.
  Ordinary RV32 retains its boxed return ABI. The out-of-order literal
  improved on both widths. Ordered calls stay ordered.
- Sol `List.concat` reverses the outer spine and prepends each chunk with
  append. For 400 lists of ten, three M4 runs took 281/255/256 ms before
  and 3/2/2 ms after (millisecond resolution). The regression covers empty
  input, empty chunks, element order and nested lists.

## Short answer (audit baseline)

The 26 December [optimization check](2026-12-26-OPTIMIZATION-CHECK.md)
measured G1 and G3–G10 at 0.74–1.00× the hand-lowered instruction counts.
After `74b62fa`, the five G2 programs in the cross-check also reached 1.00×.
That result covers those particular loop shapes. Five areas still warrant work.

1. **Composition gaps between passes that each work alone** — a product
   returned by a non-inlined helper can still be boxed on the next
   loop iteration. The `piped` kernel's `range |> map |> sum` still builds both
   lists, because it mixes prelude `List.map` into a `std/list` pipeline
   (see #2 and the cross-check below).
2. **Profile gates** — private result registers depend on the target and
   calling convention. Inline allocation separately needs a compatible
   runtime window. QOS Native RV32 has a guarded path for both.
3. **Fixed-width arithmetic** — hosted 64-bit I32 arithmetic calls runtime
   helpers on tagged immediates. Ordinary I64 results can allocate. On RV32, I32, I64, F32
   and F64 use numeric boxes in the ordinary runtime.
4. **Runtime-system scaling tails** — several O(n)-per-event paths in
   allocation buckets, message copy, selective receive, sleeper drain,
   `loopWith` settle, and ARC lock traffic for copied heap messages.
5. **Stdlib/Sol asymptotics** — a handful of quadratic string/list/map
   algorithms, and Sol's interpreter/JIT-decline costs.

Already good, not re-proposed: inline bump allocation + exact-size buckets,
region/arena reclaim instead of tracing GC, packed message slabs with
send fast paths and zero-copy linear relay, direct actor handoff,
register fuel on A64/RV, list fusion over map/filter/fold, callback
specialization for the common capture types, dead generated-code dropping
(31% → 3% of function lines, `docs/2026-12-25-UNUSED-GENERATED-CODE.md`).

---

## Findings and candidate optimizations

### 1. Product-return ∘ field-worker composition (generalised G2)

- **Where:** `compiler/Core/Typed/FieldWorkers.hs:659-704` (`candidate`:
  recursive leaves must be the parameter, failing, or a product *built in
  place*); `compiler/Core/Typed/ProductReturns.hs:192-200,270` (sites are
  only destructuring contexts); pass order `compiler/Compiler/Compile/Link.hs:132,160`
  (field workers before product returns).
- **Observed on RV64:** in the recursive helper probe below, both functions
  get field workers. The step worker still returns a record pointer. The
  caller passes it to `$loop.in.recorded`, which loads the two fields at
  offsets 8 and 16 and jumps back to the scalar worker.
- **Separate control:** the direct construction probe also emits allocation
  code in `recorded` on a path back into the loop. Check each path before
  attributing all allocations to the helper boundary. Static sites do not
  establish how often a particular input allocates or refills the heap.
- **Impact:** the historical 2.55–3.33× gap belonged to the original G2
  programs, now at 1.00×. There is no measured ratio for these new probes.
- **Next test:** compare both probes with a scalar loop on identical inputs.
  Count executed instructions and allocated bytes at several iteration counts.
  Inspect the loop back edge separately from the final returned record.
- **Candidate change:** teach product returns about arguments to known
  field workers, or expose eligible result shapes before worker selection.
  Preserve argument evaluation order, trapping behavior and region lifetimes.

- **Measured review.** RV64 instructions and heap growth per step, 10,000
  steps, `plain` 25:

  | Spelling of `recorded`'s step | Instructions | Heap bytes |
  |---|---:|---:|
  | `recorded (n - 1) (step 1 t)`, the helper probe | 229 | 19.7 |
  | the same with a helper that answers a tuple | 228 | 19.7 |
  | `(a, b) = stept 1 t; helplet (n - 1) (a, b)` | 116 | 0 |
  | two Int parameters, helper answers both | 114 | 0 |
  | `{t \| total = …, seen = …}`, a tuple or a constructor, no helper | 40 | 0 |
  | `{total = t.total + 1, seen = t.seen + 1}`, the direct probe | 95 | 19.7 |

  So the composition gap is real and costs 2.0 times plus the allocation,
  and taking the result apart before the call avoids it today. On RV32 the
  helper probe takes 161 instructions and the direct probe 90.
- **The direct probe shows a second, separate defect.** A loop that rebuilds
  its state as a record *literal whose fields are not written in name order*
  gets no field worker on rv64, a64 or x64. `built` in
  `compiler/Core/Typed/FieldWorkers.hs` takes a literal in name order only
  when it is written in that order or when every field is `quiet`, and
  `quiet` does not accept a field read such as `t.total + 1`. An update, a
  tuple or a constructor with the same fields costs 40 and allocates
  nothing. Accepting a field read of a local in `quiet` looks like a small
  change. The 26 December missed-optimizations page lists it as item 7; it
  was dropped from this page. A text search over fprisc, qos, hdl and
  fpr-video-platform found 13 functions with such a literal in a self call,
  3 of which read a field in it.

#### Reproducing the two assembly probes

Save this as `helper.fpr`. For `direct.fpr`, change only `(step 1 t)` in
`recorded` to `{total = t.total + 1, seen = t.seen + 1}`. Keep the helper
definition in both inputs. Inspect reachable code in each caller.

```text
profile base.
Tally = Record { total : Int, seen : Int }.
step : (k : Int | measure k) -> Tally -> Tally.
step k t = if k <= 0 then {total = t.total + 1, seen = t.seen + 1} else step (k - 1) t.
recorded : (n : Int | measure n) -> Tally -> Tally.
recorded n t = if n <= 0 then t else recorded (n - 1) (step 1 t).
main = (recorded 10000 {total = 0, seen = 1}).total.
```

```sh
./fpr compile --system=posix --target=rv64 helper.fpr helper.s
./fpr compile --system=posix --target=rv64 direct.fpr direct.s
```

### 2. Mixed prelude/`std/list` pipelines still materialise

- **Where:** `tests/kernel_costs.tsv` row `piped`: 229 instructions/step and
  64 heap bytes/step on RV64 vs `plain` 25/0. The kernel is written
  `L.range 1 n |> List.map (fn v -> v + 1) |> L.sum`
  (`tests/cases/kernel_costs.fpr`): `std/list` `range` and `sum`, but the
  prelude `List.map` (`listMap`, `core/builtin.fpr:307-309`). Fusion
  verifies `std/list` shapes only (`compiler/Core/Typed/ListFusion.hs:1253-1265`).
- **Correction (cross-check, 2026-12-29):** the original reading here, and
  `docs/2026-12-25-KERNEL-COSTS.md`'s "`std/list`'s `range` does not fuse,
  so both lists are built", are wrong for an all-`std/list` pipeline.
  Callgrind at n=10000, same answer `50015000`: mixed spelling 1,866,128
  Ir; all `std/list` 432,332 Ir; hand loop 473,610 Ir. Remarks for the
  all-`std/list` version show `$typed.listfusion` and `foldRange`; the
  mixed version keeps `_rangeGo` and `List.map`. Isolated RV64 `piped`
  measured 226 instructions/step and 64 B/step, matching the table.
- **Impact:** the isolated RV64 mixed kernel retired about 8.94× as many
  instructions as `plain` and grew the heap by about 64 B/step. The Linux
  Callgrind comparison against the all-`std/list` spelling is about 4.32×.
  Neither ratio predicts arbitrary mixed pipelines. Keep both spellings in
  the suite. The isolated RV64 `built` control cost 151 instructions and
  about 32 B per step while constructing an actual list.
- **Eliminate:** teach fusion the prelude `List.map` (and kin), for example
  by proving it equal to `std/list.map` and rewriting it before fusion; or
  write the kernel entirely in `std/list`. A new fold∘map∘range rule is not
  what this kernel needs.
- **Effort/risk:** small–medium; trap-order semantics are already pinned
  for the existing targets and must be preserved.
- **Docs:** the kernel-costs note should be corrected to name the mixed
  spelling as the cause.

- **Measured review.** Confirmed, and larger than the Callgrind ratio.
  Instructions for 10,000 elements: mixed 2,287,491 with 640,224 heap bytes
  on RV64 and 2,049,374 on RV32; all `std/list` 234,459 and 382,952 with no
  heap growth. That is 9.8 times on RV64 and 5.4 times on RV32, and the
  fused pipeline is slightly cheaper than the hand loop.
- **Few programs are affected.** Most files that call `List.map` have bound
  the name `List` to `std/list` itself, and those already fuse. 13 files
  import `std/list` under another name and call the prelude's `List.map`
  or `List.fold`; 10 of them are tests, and the two spellings meet in one
  pipeline only in tests. `examples/pos1.fpr`, `printers.fpr` and
  `inventory.fpr` compile to the same code with the fix. The fix is small
  (at a fusion site the pass reads the prelude's two functions as
  `std/list`'s, after matching their bodies), so it is worth having for
  whoever writes the prelude's spelling next, but it is not first. An
  earlier version of this note counted 79 files by the name `List` alone
  and ranked the item first; that count was wrong.

### 3. Private returns and inline allocation have separate gates

| Target | Private typed product width | Inline constructor allocation |
|---|---|---|
| HostedBase, 64-bit | Backend width, zero on DirectQX64 | Eligible with the required hart access and cell layout |
| QosApp, 64-bit | 0 | No hosted bump path |
| Builtin and raw units | 0 | Separate heap contracts |
| Ordinary RV32 | 0 | No default portable window assumption |
| Eligible QOS Native RV32 with `FPR_QOS_NATIVE_OPT=1` | 2 | Eligible with `HartTp`, bump enabled and a supported cell |

These are upper bounds with pair returns enabled. A zero width disables a
private convention. Inlining, immediate constructors and local elimination
can still remove allocations. Variant results have additional specialization
and site checks. Public entries retain their normal calling convention.

- **Returns:** see `compiler/Compiler/Compile/Emit.hs:293,341–346` and
  `compiler/Codegen.hs:461–467`. A backend register count alone does not
  authorize the compiler to change a caller or callee. Keep raw exports out
  of experiments and check both ends of every private call.
- **Allocation:** `compiler/Codegen/Policy.hs:99–100` covers the hosted path.
  The separate W32 branch in `compiler/Codegen/Target/RV.hs:736–748` also
  depends on `compiler/Compiler/Compile/Target.hs:132–149`. Bare-metal code
  can use the same thread register without a valid allocation window.
  `nativeQosTarget` in `compiler/Compiler/CommandLine.hs:181–189` excludes
  loaded apps, libraries, raw units and Builtin. Verify window ownership,
  refill behavior and allocation accounting before extending this path.
- **Validation:** change one gate per experiment. Track text size, retired
  instructions, cache fills and cycles. The [QOS replay](2026-12-26-QOS-OPTIMIZATION-AUDIT.md)
  spent 1.87% more cycles despite retiring fewer instructions. Retain the
  [RV32 allocation budget](2026-12-27-RV32-ALLOCATION-BUDGET.md).

### 4. RV32 scalar path is runtime-call bound

- **Where:** RawInts loop versioning W64-only (`compiler/Codegen/Simplify.hs:90`)
  — RV32 Int loops keep tagged ops with bignum slow-path tag tests per op,
  and 31-bit Int overflows *more* often. Float inline W64-only
  (`compiler/Codegen/Expression.hs:93,1048-1145`): F64/F32 ops are C calls
  on RV32. Both result types allocate ordinary numeric leaves. The 32-bit
  F32 payload fits a register, but arbitrary float bits can resemble a tagged
  integer or a pointer. `runtime/numeric.inc:18–51` explicitly uses `T_BITS`
  variants 5 and 6 for F64 and F32 on RV32.
- **Impact:** the recorded RV32/RV64 instruction counts per step are
  `float` 559/23, `word32` 255/54 and `word64` 250/75. The `float` loop uses
  **F64**. It gives no isolated estimate for F32. Persistent `Vector.get`
  remains a call on hosted RV64 too. See #6.
- **Next steps:** test W32 integer loop versioning with 31-bit fit checks
  and exact overflow fallback. Assess guarded string and vector reads
  independently. For F32, separate targets with floating-point instructions
  from soft-float targets. Keep raw bits within proven typed paths and box
  at ordinary value boundaries. Test NaNs, signed zero and transport through
  generic containers. On RV32IMAC, measure integer and memory work first.

### 5. Hosted I32 calls and I64 allocations

- **I32 representation:** `runtime/i32.h:5–26` packs a signed, sign-extended
  32-bit value as a tagged immediate on 64-bit machines. Only the RV32
  branch allocates a `T_BITS` leaf for that result. The compiler's
  `Managed` classification alone says nothing about a heap allocation.
- **Measured evidence:** the hosted x86-64 loop calls two additions and a
  conversion per iteration. In the isolated QEMU runs, RV64 `word32` took
  about 54 instructions/step with zero measured heap growth. RV32 took
  about 255 instructions/step and grew the heap by 196,608 bytes over
  10,000 steps. Heap growth depends on reuse and is not an allocation count.
- **Candidate change:** inline common W64 I32 arithmetic, comparisons and
  conversions using the current tagged representation. Match the wrapping,
  signedness and shift checks in `runtime/i32.c`. Test extrema and overflow
  against the runtime. No public ABI change is needed for these operations.
- **I64 is different:** ordinary results use a numeric leaf
  (`runtime/numeric.inc:583–612`), with a separate raw Builtin path.
  W64 raw forwarding can avoid materialization. Inspect remaining reboxes
  and calls for shifts, division, unary operations and conversions separately.
  The isolated RV64 `word64` loop took about 76 instructions/step with
  196,640 bytes of heap growth over 10,000 steps.

- **Measured review.** The calls are as described: on a64, x64 and rv64 the
  I32 loop calls `I32.+` and `I32.truncN`, and the I64 loop calls the
  allocator. On an Apple M4 a step costs about 1 ns for Int, 2 ns for I32
  and 3 ns for I64 and F64. But no hosted program uses I32: every user
  outside the tests is `profile builtin` board code (`machine/`,
  `std/tangnano20k`, the QOS virt drivers, the Spectre-MPU firmware), which
  has its own inline adapters. I64 outside tests is in
  `examples/wasm` and two small examples. Hosted I32 lowering therefore
  leaves the first group of work until a hosted program needs it.

### 6. Persistent reads and proven bounds are separate opportunities

- **Guarded reads first.** RV64 `indexed` calls persistent `Vector.get`.
  The guarded path in `compiler/Codegen/VectorRead.hs` serves `Vector.Lin.get`.
  Test a persistent fast path that checks layout, tag and bounds and retains
  the existing fallback. Measure `i % 64` separately. The historical 141 and
  isolated 135 instructions per step include both indexing and remainder.
- **Proof-based elimination later.** The [indexing decision](2026-12-25-INDEXING-DECISION.md)
  records duplicate-check costs of 15–72%. A proof of bounds applies only
  to the specific index and collection whose length was established. Retain
  representation checks unless separately justified. Keep the checked path
  whenever proof is unavailable. This is independent of whether Builtin
  should reject programs with open indexing obligations.

- **Measured review: the remainder is the larger half.** RV64 instructions
  per step above `plain`:

  | Loop body | Instructions |
  |---|---:|
  | `i % 64` | 77 |
  | `i / 64` | 49 |
  | `i % 10` | 117 |
  | `i % m`, `m` a parameter | 107 |
  | `band i 63` | 3 |
  | `Vector.get v 3` | 40 |
  | `Vector.Lin.get v 3` | 11 |

  A guarded persistent read can save about 29 of `indexed`'s 141; a mask for
  the remainder saves about 74. `%` on Int is a call of the prelude's
  `Int.mod` (`compiler/Infer/Operators.hs`, `core/builtin.fpr`) and is not
  among the operators the code generator expands. For the floored remainder,
  `x % 2^k` equals `x & (2^k - 1)` for negative small Ints too, so a
  constant power of two needs only the small-Int test and the existing call
  as fallback. No known length is needed, contrary to the cross-check's
  aside. Division by a constant is the same kind of work. On RV32
  `Vector.Lin.get` costs 61 against 34 for the persistent read, so the
  guarded read is a 64-bit matter. Remainder by a constant appears in 29
  files here and 26 in QOS.

### 7. Return-twin and callback admission declines (the missed-audit residue)

Each is one allocation or one indirect call per call/iteration for a common
shape; all are contained extensions of patterns a sibling pass already has.

- **ProductReturns leaves:** every leaf must be made/call/trap
  (`ProductReturns.hs:130-140`) — returning the parameter unchanged on one
  path (`step s = if … then s else {…}`), a record update
  `{s | x = …}` (`PlannedUpdate` not in `made`), or a nullary product
  function gets no twin. Fix: Var-leaf reads fields from the parameter;
  PlannedUpdate leaf = preserved + replaced fields. Low–medium.
  PlannedUpdate is a missed-audit hypothesis (#6), still unimplemented;
  Var-leaf not noted anywhere.
- **VariantReturns:** entries only uncaptured `EntryCode`
  (`VariantReturns.hs:117-127`) — captured `$typed.mono.*` and `JoinCode`
  entries that ProductReturns supports are excluded; `scalar` excludes
  `Addr` and boxed 1-word payloads (`Option (List a)` boxes); sites miss
  `LetPattern`/`FunctionMatch` scrutinees. Fix: mirror ProductReturns.
  Low–medium. Missed-audit hypothesis #1, partially implemented
  (F32/F64/I32/I64 payloads done; entries/payload widening not).
- **Callback `plain`:** captures of `I64`/`I32`/`Addr`/`List`/ADT fail
  `safeKnown` (`Callback.hs:712-721`) and the HOF call stays indirect
  (`fpr_apply` + possible PAP alloc), though `localClosure` already uses
  the broader `captureValue` check. Mixed dictionary records
  `{step = fn…, limit = 100}` are all-or-nothing `KnownRec`. Fix:
  arrow-free check in `safeValue`; track known-function subset of fields.
  Medium (ownership proof). Missed-audit hypothesis #3, unimplemented.
- **`cheapBranches` float exclusion:** conditional F64 tuple/record locals
  allocate because `Reuse.cheap` (`Reuse.hs:340-353`) admits string
  literals and bitwise ops (done) but not float literals/primitives,
  unary ops, or `Sequence`. `FieldWorkers.atom` likewise has no float
  literals; `LocalProducts.written` misses saturated constructor
  applications. Fix: extend `cheap` (type-checked float names). Low.
  Missed-audit #2/#7 residue.

- **Measured review.** RV64 instructions per step or element, heap bytes in
  brackets where the loop allocates:

  | Shape | Declined | Nearest accepted |
  |---|---:|---:|
  | helper may answer its parameter unchanged | 187 (6.6) | 50, a literal or update leaf |
  | callback captures a constructor | 210 | 39 by hand |
  | callback captures a `List` | 203 | 52 by hand |
  | callback captures an `I64` | 260 (19.7) | 39, capturing an Int |
  | callback captures a tuple of Ints | 75 | 39 |
  | helper answers `Option (List Int)` | 141 (6.6) | 62, `Option Int` |
  | conditional pair of F64 | 154 (6.6) | 110, of Int |

  - **Out of date:** a record update leaf does get a twin. The field worker
    expands the update first, `$worker.ret2.$worker.fields.…` exists, and
    the cost equals a literal leaf (50, no allocation). The
    "answers its parameter" leaf is real.
  - **The callback captures are the costly ones:** five times the hand loop
    for an everyday shape, a fold whose function reads a list or a
    constructor from its surroundings. A captured Int or function is already
    free. In `examples/printers.fpr` the compiler's remarks decline 50
    callback sites for this reason (10 in `antivirus`, 14 in `swarm`); far
    more are declined because the target is computed (880, 282, 325), which
    this page does not discuss.
  - On RV32 `Option Int` from a helper also allocates (184 instructions) and
    the conditional F64 pair costs 371.
  - Read only, as described: `VariantReturns` entries and
    `Reuse.cheap`'s operator list.

### 8. Runtime scaling tails (mechanism counts; measured in the note that ends the section)

- **Bucket recycling republishes every remaining block.** In
  `runtime/runtime.c:517–544`, the owner takes the list by acquire exchange.
  For a nonempty list of length n it performs n−1 successful atomic pushes
  plus any retries. Repeating this until empty without intervening frees
  takes n(n−1)/2 successful pushes. The exact-fit `bigfree` path also scans
  for a match (`runtime/runtime.c:879–900`). Real cost depends on bucket
  occupancy and refill frequency. Prefer an owner-private remainder after
  the exchange. Preserve cross-hart publication and account for pool reset,
  migration and teardown. A simple compare-and-swap pop needs a separate
  proof that node reuse cannot invalidate the saved head and next pointer
  (the ABA problem).
- **A refused send can still pay for copying.** In
  `runtime/actors_api.inc:566–612`, the initial dead-actor check and a
  successful inline send bypass the ordinary copy. Bounded inboxes size
  and reserve before copying (`runtime/actors.c:966–1029`). Rejection at
  reservation can pay for sizing but avoids the copy. Immediate integers
  travel in their slots. On the fallback path a heap message can be copied
  and retained before the final ring push fails, for example on a full
  static channel without a bounded inbox or a receiver exiting concurrently.
  Count early refusals, late refusals and bytes copied separately. Preserve
  reservation rollback, dynamic growth and the final synchronized check.
- **`Sys.loopWith` rescans every boxed vector cell every turn.**
  `runtime/regions.inc:1048` `vec_settle` iterates all elements of all
  non-raw columns per turn with ownership checks — O(len × cols) per frame
  even if one cell changed. Fix: dirty-range/epoch tracking on writes.
  Medium. Not acknowledged.
- **Hosted `Sys.arena` can copy an escaping graph twice** (`regions.inc:965`:
  transfer copy to ownerless slab, teardown, `kp_dup` into caller pool),
  on the ordinary path without a memory plane. Explore copying directly
  from the arena to the caller or adopting the slab. Medium. Not acknowledged.
- **Message copy restarts on slab overflow** — up to 3 copies of a large
  graph (`runtime/xfer.inc:835`). Fix: size-first threshold heuristic or
  chained slabs. Small–medium. One-pass design deliberate; triple-copy
  tail undiscussed.
- **Selective receive rescans the whole queue per check**
  (`actors_chan.inc` `channel_result`/`p_res`, `sh_has_from`); spin-before-
  block multiplies it; k queued non-Results ⇒ O(k²) stream. Fix:
  per-channel Result count/index maintained at push (the `answer_in`
  cursor shows the pattern). Medium. Not acknowledged.
- **Sleeper drain scans all sleepers + reads the clock every hart-loop
  pass** (`actors_chan.inc:626`; POSIX `hal_mtime` is `clock_gettime`).
  Fix: cache nearest deadline, walk only when due. Small. Not acknowledged.
- **Generic vector costs depend on the operation.** In `runtime/vec.c:542–646`,
  `map` and `mapAs` use `row_at` and push each result. Reserve the known
  length where layout permits, retaining first-element layout inference.
  `filter` already compacts kept rows in place. `fold` updates its accumulator
  with `fpr_apply2` and returns the accumulator and vector together. Neither
  grows an output vector by pushing. Reconstructing composite rows and
  invoking callbacks can still cost time in all three. Evaluate bulk range
  copies for `split` and compare counting versus growth for `fromList`.
- **Layout derivation repeated per cell per graph walk.**
  `runtime/runtime.c:390` `layout_total` → layout-table probe behind
  `PREHEADER`, called per cell in copy sizing *and* copying, region
  adoption, equality (both sides), spine walks; `fpr_in_heap` atomically
  loads `img_inside` per cell even with no images. These walkers are the
  message/region/equality hot paths. Fix: one cached descriptor threaded
  through walker state. Medium, mechanical. Layout table documented;
  repeated derivation not flagged.
- **Buddy coalescing linear-scans free lists under the global lock**
  (`runtime/buddy.c:289`); comment assumes lists stay short, but slab
  blocks free at actor/region cadence. Fix: per-order free bitmap.
  Small–medium. Acknowledged in-code as acceptable; premise questionable.
- **Known-size growth copies capacity repeatedly** — `h_range`/`h_copyInto`
  double to a known final size, copying partly-uninitialized capacity each
  step; `fpr_realloc` never extends in place. Fix: exact-size reserve API.
  Small. Not acknowledged.
- Batch of small ones: byte-wise string equality (`prims.inc:1010`, word
  compare exists elsewhere); bigint piece converted twice in
  `strcat_pieces`; linear constructor-table scan per rendered node;
  `dtoa` exponent by repeated ×/÷10; fresh error string per parse error;
  `g_poolReset` zeroes 512 bucket entries while holding `arc_lock`;
  global atomic stat counters on hot paths (per-hart counters exist for
  scheduler stats); received-root list scan+shift per decref (O(n²)).

- **Measured review** (Apple M4, one hart unless said):
  - **Bucket recycling: worse than stated, and reached by nothing.** In a
    steady state the list never drains, so after a peak of k freed small
    vectors every later small allocation pays for k: 3.2–3.6 µs at 1,000,
    16 µs at 2,000, 44 µs at 4,000, 210–223 µs at 8,000, against about
    0.1 µs normally. In 20 of this repository's programs (the application
    benchmarks and the Benchmarks Game set) the longest small list was 5
    blocks and the longest big list 30. **The owner-private remainder would
    not work as written:** generated inline allocation tests the shared
    bucket head (`compiler/Codegen/Target/Common.hs`), so blocks held
    privately would never be reused by generated code. Putting the whole
    rest back with one compare-and-swap of an empty bucket, and falling back
    to the present loop when a concurrent free got there first, was flat at
    63–126 ns in a scratch runtime. Storing into an *empty* bucket has no
    ABA case.
  - **Sleepers: invisible on ten harts, real on one, and the fix is unsafe
    as written.** A round trip costs 206 ns with no sleepers, 486 ns with
    100, 12.1 µs with 1,000 and 73 µs with 4,000 on one hart; with ten harts
    4,000 sleepers cost nothing measurable (258 ns). The walk at
    `runtime/actors_chan.inc:626` also unlinks and reaps dead sleepers and
    honours `slp_cancel`, which `sleeper_settle` sets for a migrated actor
    that stays parked until its entry is gone. Skipping the walk until the
    nearest deadline would strand those. A cached deadline needs a second
    flag that a cancel or a death sets.
  - **`Sys.loopWith`:** confirmed, about 1.5 ns per boxed cell per turn
    (8,000 Strings 12 µs, 16,000 23 µs). Vectors of Ints cost 27–73 ns
    whatever their size.
  - **Message copy restarts: overstated.** The first two attempts stop when
    their 64 KiB slab is full, so the cost is 1.4 times per cell just above
    64 KiB and 1.0 times at two to three times that size, never three
    copies of a large graph. A separate 2 times step between 4,000 and 8,000
    cells (17 to 35 ns a cell) is not from restarts and was not explained.
  - **Arena:** two copies confirmed. A list built in an arena costs 2–3 ns a
    cell, dropped inside 3–5, taken out 27–34.
  - **Selective receive: narrower.** The full scan serves only `receiveRes`,
    which nothing outside the tests calls. `receiveFrom` reads the sender's
    own channel: 255–335 ns a round trip with 60 to 300 unread messages from
    other actors, against 227 ns with none.
  - **Buddy scan:** the code is as described; no effect was visible up to
    8 million cells (384 MB) in one arena.
  - **String equality: confirmed, and larger than "small".** `==` against
    `strCmp` on equal strings: 9 and 3 ns at 16 bytes, 22 and 5 at 64,
    85 and 11 at 256, 1,063 and 142 at 4,096, 16,704 and 2,098 at 65,536.
    The loop is in `veq_shallow` (`runtime/prims.inc`). Eight bytes at a
    time in a scratch runtime gave 6, 8, 15, 150 and 2,147 ns. A word count
    over 960,000 words did not change, so this helps long strings only.
  - Read only, as described: the `vec.c` operations, `h_range` doubling,
    `fpr_realloc`, the refused send, the layout lookup per cell, and
    `fpr_arc_incref` taking the global lock.

### 9. Stdlib asymptotics (native and Sol)

- **Quadratic string building:** `core/builtin.fpr:173` `_strTakeGo` cats
  per byte (backs `String - suffix`; `String.sub` is O(n) and Sol's
  preamble already does that); `std/view.fpr:958-983` delta JSON folds
  `String.cat` — O(output²) per Live delta. Fix: `sub` / pieces +
  `strJoin`. Small, low risk. Not acknowledged.
- **Substring search is naive O(n·m)** with per-byte calls
  (`core/builtin.fpr:205-216`, backs `indexOf/contains/count/split`);
  `startsWith/endsWith` per-byte recursion vs memcmp. Sol's
  `String.indexFrom` is worse — fresh substring + compare per position,
  bypassing the existing HAL prim. Fix: route Sol to the prim (small);
  native runtime search prim or first-byte skip via `strFindByte`
  (medium). The builtin comment notes search "were C in runtime.c" — the
  move to FP-RISC silently lost the algorithm.
- **Exact-int parsing quadratic in digits** except `String.toInt`:
  `core/builtin.fpr:244` `parseInt`, `_wireDigits` do `acc*10+d` per
  digit, copying the bignum each step. Reuse the chunked join. Small–medium.
- **Map bulk ops rebuild by insertion:** `SortedMap.split` is O(n)
  (`_treeSize` on both results, `std/sortedmap.fpr:318`); `union/filter`
  in both map types fold single inserts O(n log n) with path copying
  where merge is O(n); `equal` materialises both entry lists with no size
  pre-check. Medium.
- **List combinators:** `partition` = two filter passes (predicate 2n
  times), `unzip` two maps, `sortBy` recomputes `key` per comparison
  (O(n log n) key evaluations vs decorate-sort O(n)), `intersperse` via
  concatMap, `last`/`foldr` reverse, `unique` quadratic with no
  hash-based alternative to point at. Mostly small single-pass fixes;
  fusion already erases some in fused pipelines.
- **Per-char string transforms** (`toUpper/toLower/reverse/replace/repeat`)
  build n one-byte strings + n cons cells + join. A `strMapBytes` prim
  collapses to one allocation; Sol already has HAL equivalents native
  std doesn't use. Medium.

- **Measured review** (Apple M4; the map figures were taken under load and
  are rough):
  - **Delta JSON: the callers are in QOS.** fprisc's live pages use
    `std/livewire`'s `delta`, which joins its pieces once.
    `std/view`'s `deltaJson` is called by QOS's `programs/mods/fprlive.fpr`
    and `liveview.fpr`. With 500, 1,000 and 2,000 changed slots it takes
    161, 504 and 1,874 µs; `livewire` takes 161, 321 and 686.
  - **`String - suffix`:** quadratic, 314, 1,077 and 4,008 µs at 4, 8 and
    16 kB against nothing measurable for `String.sub`. No use of it was
    found in `std/` or the examples. One line.
  - **Search:** linear on ordinary text, 5.7–8.5 ns a byte
    (`startsWith` 2.4), and O(n·m) only on repetitive input. A constant
    factor, not an asymptote.
  - **`parseInt`:** quadratic only for thousands of digits (178 µs at 1,000
    digits, 6.1 ms at 8,000, against 7 and 124 µs for `S.toInt`), and 2.6
    times *faster* than `S.toInt` on ordinary numbers (24 against 62 µs for
    1,000 of them). A change must keep its short path.
  - **Per-character transforms:** true of `toUpper`, `toLower` and
    `reverse` (14–23 ns a byte, linear). Not true of `replace`, which
    splits and joins, or of `repeat`, which joins n references.
  - **Maps and lists,** µs at 5,000, 10,000 and 20,000 entries:
    `SortedMap.split` 28, 57, 112; `SortedMap.union` 1,395, 3,325, 7,232;
    `SortedMap.filter` 366, 800, 3,514; `Map.union` 210, 573, 2,497;
    `Map.filter` 268, 753, 1,344; `Map.equal` of maps with different sizes
    145, 391, 768 (no size test, confirmed); `partition` 80, 160, 361;
    `sortBy` with a key that builds text 2,057, 8,458, 15,876 against
    1,592, 3,356, 7,606 with the keys made once. `unique` over all-different
    values takes 563, 2,271 and 8,129 µs at 500, 1,000 and 2,000, and its
    own comment says it is quadratic.

### 10. Sol interpreter and tooling costs

- **JIT decline not cached; conversion before threshold.**
  `Sol/HandJIT.hs:214-290` caches successes only — a declined kernel
  re-runs the whole admission pipeline on every call with n≥64; worse,
  `viaJit'` (`Sol/VM/Vector.hs:164-202`) fully traverses/converts the list
  (`toTyped`: several passes + allocation) for *every* map/filter/foldl
  with an unapplied top-level fn, even n=3, before checking the 64
  threshold. Conversion was 30.5 ms of a 284 ms bench wall (2026-12-14).
  Fix: peek 64 spine cells first, single-pass classify+encode,
  negative-cache declines. Small, low risk.
- **Preamble costs to measure separately:** `String.mapCodes`/`repeat`,
  `List.concat` (foldl append), `groupby`, `find/any/has` via full
  `filter` (no short-circuit), `len/sum/rev/last` as lambda foldl (no
  scheme JIT, PAP apply per element). Small each.
- **BStr append copies the whole buffer** (`Sol/Val.hs:296-313`) despite
  the capacity bookkeeping — O(n²) total, the trap BStr exists to avoid;
  header comment claims amortized O(1). Fix: mutable buffer or chunk-list.
  Medium.
- **Actor mailbox is a list with `++` enqueue** (`Sol/VM/Actors.hs:144`)
  — O(queue) per send, O(n²) bursts; selective receive rescans per
  message; death wakes every mailbox. Fix: two-list/Seq queue, cursors.
  Medium. Shim nature acknowledged; quadratic queue not.
- **Per-call dispatch:** every non-tail call does arg-list allocation,
  tabling probe (string-keyed map, on by default), fuel IORef RMW,
  string-keyed program lookup, fresh frame array; `MkPap` does up to
  three map lookups for arity known at compile time; `Apply` allocates a
  PAP per argument. Fix: link resolved callees/arity into instructions
  (mechanism exists for wrappers), intern names. Medium.
- **Tabling LRU:** tick update path-copies a map on every hit; eviction
  scans 4096 entries per miss once full. Fix: clock/sampled eviction.
  Small.

- **Measured review** (Apple M4, the JIT comparisons alternated on and off,
  best of 25):
  - **JIT admission costs little.** Under the threshold of 64 a function the
    JIT would compile runs 8–12% slower with the JIT on than off; a function
    it declines runs 3–7% slower at any length, and a longer declined
    function showed no difference. Above the threshold a compiled map is
    three times faster. The fix is still small, but the gain is a tenth on
    short lists.
  - **`BStr`:** appending 10 bytes 1,000, 2,000 and 4,000 times takes 1.5,
    4.1 and 12.4 ms, so it does grow faster than its input, yet it is 30 to
    80 times cheaper than `s + …` (50, 229, 1,038 ms). Its users are
    `sol/examples/bstr.sol`, `sol/lib/matrix.sol` and `sol/lib/plot.sol`.
  - **`List.concat` is the one that matters.** It folds `append` from the
    left: 10, 50, 100, 200 and 400 lists of ten take 0.15, 4.0, 15.6, 63.6
    and 255.5 ms. The same fold from the right takes 0.06, 0.29, 0.52, 1.05
    and 2.2 ms. The scripts of fprisc, qos and coscad call it 246, 63 and
    107 times.
  - **`String.mapCodes` and `String.repeat`:** quadratic, about 8–15 ms at
    1,000 and four times that per doubling; `codes`, `map`, `join` and
    `map`, `join` are linear at 3–4 ms and 2.4 ms. Seven uses of `repeat`,
    one of `mapCodes`.
  - **`String.indexFrom`:** linear, but 28 times `indexOf` (1.4 ms against
    0.05 ms at 1,000 bytes). Two uses.
  - **`List.groupby`:** 2.9, 10.7 and 41 ms at 100, 200 and 400 groups.
  - **`any`, `has`, `find`:** a full pass, about the cost of `List.len`.
  - **Mailbox: the receive is quadratic, not the send.** Sending 500 to
    8,000 messages to one actor takes 0.2 to 3 ms, linear. Receiving them
    takes 0.9, 2.6, 15.6, 64.5 and 270 ms.
  - **Tabling** costs about 10% of a plain call (19.6 against 17.8 ms for
    100,000 calls, `SOL_TABLE=0`).

---

## Trade-off decisions (real cost; fixing changes representation, policy or ABI)

1. **Uniform tagged ABI / scalar baseline.** Ordinary arguments and results each
   occupy one word (63-bit tagged Int, 31-bit RV32). Bool materialises
   (`setl/movzbq` remains in both spellings — G8 closed on ratio, not on
   mechanism); W64 F64 bits travel in a GPR between FP operations.
   Hand-lowered loops were 3.5–6.6× C on x86-64 in November (G11: fuel via
   TLS/memory on x64 — A64/RV keep it in a register — overflow guards,
   duplicated adds). A private raw-scalar worker convention would help
   non-loop helper chains but is a new ABI family. Args beyond 8 (6 on
   x64) spill through hart cells; field-worker widening can push a
   function over that cliff. Exact-Int ops outside a versioned loop pay
   tag tests + bignum slow path per op; inside, an `OArithFits` per
   `+ - *` unless interval analysis discharges it (difference bounds only).
   This is the price of exact Int + fuel/WCET accounting; the question is
   how much of it the versioning/interval passes can be taught to remove,
   not whether to remove the semantics.
2. **Global ARC lock on copied heap messages.** `fpr_arc_incref`
   (`runtime/regions.inc:1455`) always locks + hash-probes; receiver drop
   decrefs under the same lock — message throughput across all harts
   serialises on one spinlock even though a fresh copy root has count
   exactly 1. Slab-level live-root count would fix it but needs a
   root-vs-child distinction. High effort, correctness-critical. Partially
   documented (archive ARC-table-churn note; per-message lock pair remains).
3. **Scheduler backlog selection O(backlog) with a division per candidate**
   (`runtime/actors_sched.inc:199`), called up to 4× per refill; backlog
   insertion past a threshold scans all harts' idle flags every time.
   Fairness/aging/WCET semantics are the product — any change re-opens the
   sched-model proofs.
4. **Entry obligations.** Stack check + fuel safepoint per entry; inlined
   callees bring their tick, removed only in recursive functions with
   body ≤1024 instructions; shallow-entry stack-check elision defaults on
   only for hosted x64. Extending shallow entry to A64/RV touches
   stack-growth contracts per runtime. Loop motion is opt-in and narrow
   (measured ≤1% on the app suite); invariant field loads repeat in loops
   because hoisting them needs the dereference-safety argument the module
   explicitly declines.
5. **Inlining/fusion/reuse proof bounds.** Recursive callees never inline;
   SSA loop splicing is single-use only (shared callees measured
   net-negative, alloc +6–14%); reuse takes only the first parameter as
   consuming slot, candidate list truncated at 128; vector fusion still
   same-op non-fold, captured fold∘filter/filter∘map remain (constrained
   by `Vector.Lin.fold` returning the transformed vector); field workers
   are all-or-nothing per parameter. These are measured trade-offs, not
   oversights — but each bound is a place ordinary code silently falls
   back to allocating, which is why the kernel-cost table matters.
6. **Code-size duplication.** A second `Hm.insertWith` with another
   function adds ~8,400 ARM64 instructions; naming a codec twice ~1,100
   (kernel-costs). Copies are all used, so dead-code dropping can't help;
   sharing them trades instruction cache against dispatch. On RV32 the
   same tension is the inline-allocation budget: all-inline was
   766,848 vs 600,308 text bytes, and P1's cache fills cost more cycles
   than the instructions saved in the QOS replay.
7. **Per-actor fixed footprint:** 4 KiB bucket array + 8 channel blocks
   with inline rings + 128 KiB initial stack, touched on spawn/recycle.
   Lazy allocation would cut many-small-actors cost at the expense of the
   SPSC/cache-line layout cross-hart throughput relies on.
8. **Builtin heap safety prefix:** 48 B before every RV32 payload
   (≥64 B per small object) + full-payload zeroing, buying forged-pointer
   safety and O(1) coalescing on bare metal. Shrinking needs a no-zero
   alloc variant + caller audit. Medium–high, ABI-adjacent.
9. **Sol constant factor:** boxed `Integer`, `[Value]` fields, `[Char]`
   strings primary with re-encoding per HAL op; JIT covers only numeric
   map/filter/foldl schemes with top-level functions — one string/data/
   lambda call demotes the whole kernel, and recursive numeric code
   outside a scheme is pure interpreter. The real fix (tagged values,
   byte-primary strings, general/hot-function JIT) is large; the
   runtime-memory proposal explicitly defers it pending counters.
   SRS dispatch overhead is already proposed
   (`docs/2026-12-26-SRS-SIMULATION-OPTIMIZATIONS-PROPOSAL.md`); pull
   request 244 made a step cost what its rules write, the dispatch index
   is not built.
10. **Acknowledged platform costs:** POSIX idle wait (corrected in the review: the 200 µs
    poll was replaced in September, an idle hart parks on a condition
    variable for at most 20 ms, `machine/unix/park.c`; four idle seconds on
    ten harts measured about 45 wake-ups a second per hart);
    persistent-vector O(n) set/push (copy-on-write by design; Sol adds a
    list round-trip on top); deterministic unseeded hashing (adversarial
    keys degrade maps to O(n²); seeding breaks iteration parity);
    pattern matching as sequential tag tests (jump-table switch possible,
    code-size vs dispatch depth; all-nullary enums already immediate).

## Recommended order and acceptance criteria

This order replaces the one written before the measured review. The
earlier P1 listed six changes of equal standing; three of them (hosted I32,
Sol buffers and JIT admission, guarded persistent reads) measured small or
without users, and two costly shapes (remainder by a constant, callback
captures) were not on it. Mixed list pipelines measured large but occur
almost only in tests, so they moved to the small items.

### P0 — Restore the benchmark: done in pull request 246

The check takes each kernel's round in a fresh actor through `T.aside`
and passes on both widths. Once it is merged, "the official cost table
remains unverified" no longer holds.

### P1 — In this order

| Work | Measured now | Possible | Evidence required before enabling |
|---|---|---|---|
| Remainder and division by a constant (#6) | 77 for `% 64` | about 3 | Negative and large Ints against `Int.mod`, both widths. |
| Callbacks that capture a List, a constructor or a word (#7) | 203–260 an element | 39–52 | The ownership argument for each capture kind; compare with the hand loop. |
| Product returns feeding field workers, with the literal-order line and the "answers its parameter" leaf (#1, #7) | 229, 95 and 187 a step | 115, 40 and 50 | Compare the probes and a scalar loop. Test region exits and evaluation order. |
| Sol `List.concat` from the right (#10) | 256 ms for 400 lists | 2 ms | Same result and order for empty and nested lists. |

### P2 — Small, each on its own

The prelude's `List.map` and `List.fold` in `std/list` pipelines (#2:
229 against 23 instructions a step, but only tests write it today);
string `==` eight bytes at a time; the one compare-and-swap in
`bucket_take`; `String - suffix` through `String.sub`; a size test in
`Map.equal`; `sortBy` with keys made once; `String.mapCodes`,
`String.repeat` and `String.indexFrom` in the Sol preamble; the Sol
mailbox's receive; `deltaJson` joined once, for QOS. Then guarded
persistent reads on 64-bit targets and Sol JIT admission, which measured
29 instructions and a tenth.

Wait for a user: hosted I32 lowering, `BStr`, the buddy scan, the sleeper
walk (and only with a flag for cancel and death), `Sys.loopWith` dirty
ranges, `parseInt` for long digit strings.

Test QOS private return widths and allocation policies independently. On
Spectre MPU, prioritize integer loops, persistent reads and allocation
reduction. Compare the same QOS Native workloads at fixed clock and cache
configuration, checking output, code size, instructions, fills and cycles.
Require target-specific evidence for F32.

### P3 — Design review

Review ARC ownership, arena transfer, scheduler fairness, proof-based
unchecked reads and raw scalar calling conventions before implementation.
The remaining admission cases in #7 can be tested independently.

## How the review measured

Compiler, runtime and library of `0d5c8aa9` with the test repairs of pull
request 246. Instruction counts use the board image and instruction clock
of `tests/sol-checks/kernel-costs.sol` (QEMU with `-icount`), 10,000 steps,
each kernel in a fresh actor, so they are exact and repeat. Times are from
an Apple M4 host, the best of three to five runs, `FPR_HARTS=1` unless a
line says otherwise; the map timings ran under other load and are rough.
The runtime changes that were tried (bucket compare-and-swap, string
equality by words) were made in a scratch copy of the runtime and are not
in the tree. The probe programs were not kept.

Not measured by any pass: the RV32 float path (#4), the private-return and
allocation gates (#3, whose references were read and match the code),
`VariantReturns` entries, the batch of small runtime items at the end of
#8, the Sol per-call dispatch and tabling eviction, and trade-offs 1 and
3 to 8.

## Follow-up review at `1be1ec8d`

The official check failed locally on RV64 with FP-RISC 0.25.0-dev. Run from
the repository root with the RISC-V compiler and both QEMU targets installed.

```sh
FPR_KERNEL_RECORD=0 FPR_HOME="$PWD" ./fpr sol tests/sol-checks/kernel-costs.sol
```

```text
plain 10000 253056 0
[ERR] withMailbox: this actor already has a typed mailbox
```

The first count differs slightly from the Linux run below. Both stop on
the same second mailbox claim. This failure prevents a full table comparison.
The RV64 probes in #1 were compiled and inspected only. Source checks covered
the representation and profile gates, send admission, bucket recycling,
generic vector operations, arena copies and selected Sol paths. No board
timings, new speedup measurements or baseline updates were made.

## Original Linux cross-check, 2026-12-29

A separate read-only check of the same tree (`e3dabbd`, `fpr 0.25.0-dev`,
GHC 9.8.2, x86-64 Linux) measured with QEMU `-icount`, callgrind and
emitted assembly. It corrects #2 above and adds the following.

- **G2 re-measured end-to-end.** Callgrind medians of 3, instructions per
  iteration after subtracting `empty`:

  | Program | Ir/iter | vs hand-lowered |
  |---|---:|---:|
  | `a14` newtype loop state | 18.286 | 1.00 (`h14` 18.285) |
  | `a14r` single-field record | 18.286 | 1.00 |
  | `a19` F64 3-field record | 22.227 | 1.00 (`h19` 22.227) |
  | `a19i` Int 3-field record | 26.448 | 1.00 (`h19i` 26.447) |
  | `a16` `{s \| …}` update | 24.443 | 1.00 (`h16` 24.443) |

  The only allocation left in the `a14` worker is the final `Meters` box
  on return. List fusion still fires on the audit pipelines (`a08` 27.767
  Ir/iter fused vs 99.921 with `FPR_NO_LIST_FUSE=1`), and helper-wrapped
  `std/list` pipelines now fuse (`helper_pipe` 320,738 Ir vs `direct_pipe`
  339,189).
- **`kernel-costs` does not finish on this tree.** After the first kernel:

  ```
  plain 10000 252999 0
  [ERR] withMailbox: this actor already has a typed mailbox
  *** FPRISC PANIC [actor 0]: withMailbox: this actor already has a typed mailbox ***
  ```

  `tests/cases/kernel_costs.fpr` calls `T.withMailbox` once per kernel, and
  `1ccf3f41` (the parent of `e3dabbd`) makes a second claim fail
  (`std/typedactor.fpr:66-68`). The kernel figures in this audit are from
  `tests/kernel_costs.tsv` and from runs with a one-time mailbox claim, not
  from the official check.
- **Isolated kernel costs** with a one-time mailbox claim (QEMU instructions,
  heap bytes, n=10000):

  ```
  # RV64
  plain 10000 252999 0
  piped 10000 2262240 640224
  built 10000 1514192 320224
  word32 10000 542538 0
  word64 10000 755592 196640
  indexed 10000 1350581 0
  scanned 10000 262594 0
  # RV32
  plain 10000 402954 0
  piped 10000 2026845 640128
  built 10000 1372736 320128
  word32 10000 2545867 196608
  ```

  These agree with the figures above (`word32` 54/step RV64, 255/step RV32;
  `word64` 76/step, ~20 B/step), except `indexed`, which measured 135/step
  on RV64 rather than 141.
- **`built` on RV32 rose** from 1,198,885 to about 1.37M instructions; the
  27 Dec table update records 1,388,303. Attribution to `74b62fa` remains a hypothesis
  pending a bisect.
- **The sequential heap measurements were sensitive to reuse.** Run in
  sequence, cheaper RV32 pair/record loops left fewer recycled slots for
  later kernels (sequential `word32` heap32 523,328; isolated 196,608).
  `7118f94d` isolates each kernel in a fresh actor.
- **Persistent `Vector.get` is a C call even on hosted RV64**
  (`fpr_g_Vector_x2eget_call2` in the `indexed` loop). `Vector.Lin.get` has
  a guarded inline read (`compiler/Codegen/VectorRead.hs`); giving the
  persistent `Vector.get` the same read, and strength-reducing `i % 64`
  when the length is known, is a separate win from the RV32 gates in #4.
- **Hosted `I32`:** the `word32` loop on x86-64 calls `fpr_g_I32_+_call2`
  twice and `fpr_g_I32_truncN_call1` once per iteration. These calls use
  tagged I32 immediates on this target. Raw Builtin
  already has inline wrapping adapters
  (`compiler/Codegen/Target/RV/ScalarAdapters.hs`) that #5 could reuse.

Not checked by the cross-check: the runtime scaling tails (#8), stdlib
asymptotics (#9), Sol items (#10), and most of the trade-off list. Not run:
native AArch64 or board runs, a stable actor-latency figure, QOS images,
and a bisect of the `built` RV32 rise.
