# FP-RISC runtime and code generation overhead

**29 December 2026 · Corrected audit**

The original audit used `e3dabbd2`. The review used `1be1ec8d`, which differs
from that baseline only in this document. The scope is execution of generated
programs, the runtime and Sol. Compiler build time is outside the scope.

**Reading the evidence.** The original survey used source inspection and
existing measurements. The Linux cross-check below added Callgrind and QEMU
results. The follow-up review reproduced the official benchmark failure and
inspected two new RV64 assembly probes. The official cost table remains
unverified on this revision. Instruction counts, heap growth and elapsed
cycles are different metrics. Priorities below are proposals, not measured
speedups.

## Short answer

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

### 8. Runtime scaling tails (mechanism counts, not measured)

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
   (`docs/2026-12-26-SRS-SIMULATION-OPTIMIZATIONS-PROPOSAL.md`), unimplemented.
10. **Acknowledged platform costs:** POSIX idle 200 µs `nanosleep` poll;
    persistent-vector O(n) set/push (copy-on-write by design; Sol adds a
    list round-trip on top); deterministic unseeded hashing (adversarial
    keys degrade maps to O(n²); seeding breaks iteration parity);
    pattern matching as sequential tag tests (jump-table switch possible,
    code-size vs dispatch depth; all-nullary enums already immediate).

## Recommended order and acceptance criteria

### P0 — Restore the benchmark

Claim the parent mailbox once around the kernel sequence in
`tests/cases/kernel_costs.fpr`. Pass that inbox to the timing helper.
Keep one fresh child per kernel so earlier allocations do not prime the
next measurement. Preserve the runtime guard against duplicate claims.
Run the official check to completion on both widths, verify the answers
and inspect regressions before updating any baseline.

### P1 — Six independent changes

| Work | Evidence required before enabling |
|---|---|
| Mixed prelude and std/list fusion (#2) | Compare mixed, all-library and hand loops. Check results, callback order, traps, instructions and heap growth. |
| Product returns feeding field workers (#1) | Compare both probes and a scalar loop. Separate final boxes from per-iteration work and test region exits. |
| Hosted I32 lowering (#5) | Compare edge values with runtime results and verify fewer calls in emitted code. |
| Guarded persistent vector reads (#6) | Measure indexing separately from remainder. Test invalid indices and unsupported layouts against fallback. |
| Sol buffers and JIT admission (#10) | Sweep append sizes, short lists and repeated declines. Cache only stable refusals for the same program and type context. |
| Standard library algorithms (#9) | Test scaling for strings and collections. Preserve callback order, failure behavior and observable effects. |

### P2 — Runtime and target experiments

Measure bucket churn, late send failures, sleeper scans and generic vector
mapping before changing the runtime. Test QOS private return widths and
allocation policies independently. On Spectre MPU, prioritize integer loops,
persistent reads and allocation reduction. Compare the same QOS Native
workloads at fixed clock and cache configuration, checking output, code size,
instructions, fills and cycles. Require target-specific evidence for F32.

### P3 — Design review

Review ARC ownership, arena transfer, scheduler fairness, proof-based
unchecked reads and raw scalar calling conventions before implementation.
The remaining admission cases in #7 can be tested independently.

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
