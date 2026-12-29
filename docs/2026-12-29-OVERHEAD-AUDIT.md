# FP-RISC remaining runtime/codegen overhead — audit at `e3dabbd`

Date: 2026-12-29. Tree: `origin/main` `e3dabbd` ("Simplify Sol sequencing and
error propagation"), read in a detached worktree. Scope: runtime overhead in
generated code and the runtime system — checks, boxing, allocation, dispatch,
calling convention, regions/ARC, actors, stdlib algorithms, Sol. Not compiler
compile-time. No benchmarks were re-run; impact figures are either quoted from
in-tree measurements (named) or mechanism counts (operations per event), and
are labelled as such.

## Short answer

Yes. The abstraction layer is mostly closed — G1, G3–G10 of the 23 Nov
zero-cost audit measured 0.74–1.00× hand-lowered on 26 Dec
(`docs/2026-12-26-OPTIMIZATION-CHECK.md`), and the measured G2 shapes
(record/newtype as loop state) were closed by `74b62fa` the same night
(`FieldWorkers` now hoists non-atom siblings; `tests/OptRegression.hs:326-383`
asserts zero `OMake` in the loop worker for those shapes; the cross-check
below re-ran the measured programs end-to-end and found them at 1.00×
hand-lowered). What remains is concentrated in five places:

1. **Composition gaps between passes that each work alone** — a product
   returned by a non-inlined helper and fed into a loop/another helper still
   boxes; the `piped` kernel's `range |> map |> sum` still builds both
   lists, because it mixes prelude `List.map` into a `std/list` pipeline
   (see #2 and the cross-check below).
2. **Profile gates** — QosApp-64, Builtin and plain RV32 get width-0
   product/variant returns, no inline bump allocation, and (RV32) a
   runtime-call-bound scalar path.
3. **Fixed-width numbers on hosted profiles** — I32 is a C call + box per op;
   I64 boxes outside loops; F64/F32/I64 are boxed/runtime calls on RV32.
4. **Runtime-system scaling tails** — several O(n)-per-event paths in
   allocation buckets, message copy, selective receive, sleeper drain,
   `loopWith` settle, and a global ARC lock taken twice per heap message.
5. **Stdlib/Sol asymptotics** — a handful of quadratic string/list/map
   algorithms, and Sol's interpreter/JIT-decline costs.

Already good, not re-proposed: inline bump allocation + exact-size buckets,
region/arena reclaim instead of tracing GC, packed message slabs with
send fast paths and zero-copy linear relay, direct actor handoff,
register fuel on A64/RV, list fusion over map/filter/fold, callback
specialization for the common capture types, dead generated-code dropping
(31% → 3% of function lines, `docs/2026-12-25-UNUSED-GENERATED-CODE.md`).

---

## Clear wins, ranked

### 1. Product-return ∘ field-worker composition (generalised G2)

- **Where:** `compiler/Core/Typed/FieldWorkers.hs:659-704` (`candidate`:
  recursive leaves must be the parameter, failing, or a product *built in
  place*); `compiler/Core/Typed/ProductReturns.hs:192-200,270` (sites are
  only destructuring contexts); pass order `compiler/Compiler/Compile/Link.hs:132,160`
  (field workers before product returns).
- **Overhead:** loop state produced by a helper that doesn't inline
  (recursive callee, weight >64 in a recursive caller / >24 elsewhere,
  cross-unit) allocates every iteration, or the loop gets no field worker.
  Inlining is the only bridge between the two twins.
- **Impact:** measured G2 gap was 2.55–3.33× hand-lowered, ~35–50 extra
  instructions/iteration in 18–26-instruction loops (alloc + load fields
  back). Any non-inlined step function in a loop pays it. This is the
  MVU-state / nbody-record shape.
- **Eliminate:** (a) product-returns pre-pass before field workers, teach
  `shaped` to recognise a call to a ret-twin as a shaped leaf; or
  (b) a ProductReturns site kind "argument of a known field-worker/self
  call". (a) is more general.
- **Effort/risk:** medium; evaluation-order and region-exit rules need
  re-checking at argument sites.
- **Docs:** not acknowledged — the missed-optimizations audit treats the
  passes separately. The original G2 programs have now been re-measured
  end-to-end (cross-check below): the in-place shapes are 1.00×. The
  2.55–3.33× figure above was measured on those old in-place shapes; the
  non-inlined-helper composition this item describes has not been
  measured, so its impact here is an estimate.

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
- **Impact:** ~9× the hand loop and 64 B/step allocation whenever a
  pipeline mixes the prelude `List` functions with `std/list`. `built` (cons
  recursion) is 153/step, 32 B/step (isolated: 151/step) — inherent, that's
  the data structure.
- **Eliminate:** teach fusion the prelude `List.map` (and kin), for example
  by proving it equal to `std/list.map` and rewriting it before fusion; or
  write the kernel entirely in `std/list`. A new fold∘map∘range rule is not
  what this kernel needs.
- **Effort/risk:** small–medium; trap-order semantics are already pinned
  for the existing targets and must be preserved.
- **Docs:** the kernel-costs note should be corrected to name the mixed
  spelling as the cause.

### 3. Profile gates: product/variant returns and bump allocation off outside HostedBase

- **Where:** `compiler/Compiler/Compile/Emit.hs:341-378`
  (`typedProductWidth`: HostedBase-64 → backend width, RV32 only under
  `FPR_QOS_NATIVE_OPT=1` → 2, else 0); `compiler/Codegen.hs:461-467`
  (width 0 for DirectQX64 and RV32); `compiler/Codegen/Policy.hs:100`
  (inline bump allocation requires HostedBase). Builtin-64 additionally
  loses field workers/reuse/local-products (`Link.hs:108-132`).
- **Overhead:** on QosApp-64 (qa64/qrv64/qx64), Builtin and plain RV32,
  every Option/Result/pair-returning helper boxes its result and every
  surviving allocation is an `fpr_alloc` call. qa64/qrv64 backends already
  supply 8 product registers — only the profile test zeroes them. RV32
  width 2 excludes 3+-field products (a0–a7 exist).
- **Eliminate:** admit QosApp/Builtin at backend width (private twins don't
  cross the host ABI; public entries stay boxed); plain RV32 at width 2,
  consider 4–8; plain-RV32 bump is the qos-native path minus the opt-in.
- **Effort/risk:** low code, medium validation. Code-size/cache risk is
  real and measured: QOS P1 replay retired fewer instructions but cost
  +1.87% cycles from cache fills (`docs/2026-12-26-QOS-OPTIMIZATION-AUDIT.md`
  §5). Gate per profile, measure, keep the allocation-budget tool
  (`docs/2026-12-27-RV32-ALLOCATION-BUDGET.md`) in the loop.
- **Docs:** acknowledged for QOS (§2.1/§2.3, opt-in RV32 only); Builtin
  not discussed.

### 4. RV32 scalar path is runtime-call bound

- **Where:** RawInts loop versioning W64-only (`compiler/Codegen/Simplify.hs:90`)
  — RV32 Int loops keep tagged ops with bignum slow-path tag tests per op,
  and 31-bit Int overflows *more* often. Float inline W64-only
  (`compiler/Codegen/Expression.hs:93,1048-1145`): F64/F32 ops are C calls
  on RV32 and F64 results are boxed leaves that allocate. Vector/string
  fast reads require W64 + Hosted/Qos (`VectorRead.hs:33-35`,
  `StringRead.hs:28-31`) — a C call per `Vector.Lin.get`/`String.at`.
  No InlineCalls/TRMC/reuse/normalize on RV32.
- **Impact:** kernel table, per step RV32 vs RV64: `float` 559 vs 23
  instructions, `word32` 255 vs 54, `word64` 250 vs 75, `indexed` 145 vs
  141 (the remainder + checked read are calls on both). Per-op C call vs
  1–3 inline instructions is likely the largest RV32 delta after allocation.
- **Eliminate, in value/effort order:** F32 inline on RV32 (bits fit the
  word); RawInts at W32 (fit tests at 31 bits; `Interval` already runs at
  W32); guarded string/vector reads at W32; F64 inline with
  unbox/rebox or a raw-pair convention (check hard-float first — on
  soft-float targets inline F64 is a libcall anyway).
- **Effort/risk:** medium each.
- **Docs:** QOS audit §4 notes RV32 lacks reuse/TRMC/LoopCalls; the
  float/vector-read gates are not itemised. Kernel-costs acknowledges
  `word32/64`/`indexed` prices.

### 5. I32 arithmetic is a C call + box per op (hosted); I64 boxes outside loops

- **Where:** no I32 lowering in `compiler/Codegen/Expression.hs`;
  `compiler/Representation/Primitives.hs:165-202` shows I32 `Managed`
  (boxed) with runtime entries for every op including `+` and comparisons.
  I64 `+ - *`/bit-ops/comparisons inline unbox/op/rebox on W64, but
  `/ %`, shifts, `neg/not/clz/ctz/popcnt`, conversions stay C, and the
  rebox allocates whenever raw-bits forwarding can't apply (non-loop code,
  escaping result).
- **Impact:** kernel `word32` 54 instructions/step RV64 vs `plain` 25;
  `word64` 75/step and ~20 heap bytes/step. "The hosted profiles where
  `Int` is the cheaper number" (kernel-costs) — fixed-width code pays for
  the width it asked for.
- **Eliminate:** mirror the I64 inline treatment for I32 on W64
  (unbox/op/rebox, comparisons to predicate); add I64 shift/neg/not
  inline. The bigger version — I32 as bits-in-word like F32 — is ABI-wide.
- **Effort/risk:** low–medium for inline ops.
- **Docs:** prices acknowledged in kernel-costs; no fix proposed there.

### 6. A proved index is still tested; no unchecked read exists

- **Where:** `docs/2026-12-25-INDEXING-DECISION.md`: "today a proved index
  is still tested by the operation… No such read exists." Guarded
  vector/string reads pay tag test + length load + 2 compares per access
  with C fallback on miss. Kernel `indexed` is 141 instructions/step on
  RV64 (includes `i % 64` remainder call); `scanned` 26/step.
- **Eliminate:** an unchecked read used after the compiler's own test or
  proof — makes proved indexing cheaper than now and would let the
  `(in f)` precondition naming come back for free (it was removed because
  the second test cost +15–72% on scan/index kernels).
- **Effort/risk:** medium; the proof must be the one the interval/precond
  pass already discharges, so the trusted surface is the prover.
- **Docs:** acknowledged, explicitly "separate work". Builtin refusing
  unproved indexes is decided-not-for-1.0 (139 open indexes on the ledger).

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

- **Bucket reuse is O(bucket) CAS per allocation.**
  `runtime/runtime.c:528` `bucket_take` exchanges the whole free-list head
  to NULL, takes one block, CAS-pushes every remaining block back
  individually; same for exact-fit `bigfree` (`:879-896`). After a region
  frees many same-size cells, the next allocation of that size is O(n)
  atomic RMWs on one cache line — worst in exactly the churn buckets exist
  for. Fix: pool-private local remainder list, or pop-one CAS loop.
  Small–medium. Not acknowledged.
- **Send copies before learning the mailbox is full.**
  `runtime/actors_api.inc:566` `fpr_send_as` deep-copies + ARC-increfs,
  then `chan_send` discovers full/dead and decrefs; the inline attempt
  already resolved the channel (and for fan-in >7 senders scanned the
  shared ring under `shlock`, up to 64 slots), and the fallback repeats
  both. Backpressure loops pay a full graph copy per refused send; fan-in
  pays ~2×64 tag compares under a spinlock per small message. Fix:
  capacity pre-check on the resolved channel, pass the channel through,
  cache shared-ring membership. Medium. Not acknowledged.
- **`Sys.loopWith` rescans every boxed vector cell every turn.**
  `runtime/regions.inc:1048` `vec_settle` iterates all elements of all
  non-raw columns per turn with ownership checks — O(len × cols) per frame
  even if one cell changed. Fix: dirty-range/epoch tracking on writes.
  Medium. Not acknowledged.
- **`Sys.arena` copies the result graph twice** (`regions.inc:965`:
  transfer copy to ownerless slab, teardown, `kp_dup` into caller pool),
  contradicting its own "one deep copy" comment. Fix: copy directly
  arena→caller or adopt the slab. Medium. Not acknowledged.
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
- **Generic vector tier reconstructs rows and grows by push.**
  `runtime/vec.c:542-639`: map/filter/fold allocate a tuple per SoA row
  and `h_push` per element (capacity checks + doubling copies) despite
  known input length; `h_split` row-reconstructs both halves though
  `vcopy_range` memcpy exists; `fromList` push-doubles without counting
  (persistent version already counts). Fix: presize + direct column fill.
  Small–medium, localised. Mostly unacknowledged.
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

### 10. Sol-only clear wins (scripting/tooling speed, not native programs)

- **JIT decline not cached; conversion before threshold.**
  `Sol/HandJIT.hs:214-290` caches successes only — a declined kernel
  re-runs the whole admission pipeline on every call with n≥64; worse,
  `viaJit'` (`Sol/VM/Vector.hs:164-202`) fully traverses/converts the list
  (`toTyped`: several passes + allocation) for *every* map/filter/foldl
  with an unapplied top-level fn, even n=3, before checking the 64
  threshold. Conversion was 30.5 ms of a 284 ms bench wall (2026-12-14).
  Fix: peek 64 spine cells first, single-pass classify+encode,
  negative-cache declines. Small, low risk.
- **Preamble quadratics native std fixed:** `String.mapCodes`/`repeat`,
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

1. **Uniform tagged ABI / scalar baseline.** Every parameter/result is one
   tagged word (63-bit Int, 31-bit RV32); Bool materialises
   (`setl/movzbq` remains in both spellings — G8 closed on ratio, not on
   mechanism); F64 is bits in a GPR shuttled to FP registers per op.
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
2. **Global ARC lock twice per heap message.** `fpr_arc_incref`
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

## Suggested order

1. Fix the `kernel-costs` mailbox panic so the table can be re-checked.
   G2 is re-measured (1.00×); add the non-inlined-helper loop variant as a
   regression probe and measure it (#1). Prelude `List.map` fusion (#2).
2. Cheap admission widenings: float `cheap`, VariantReturns
   entries/sites, ProductReturns Var/PlannedUpdate leaves (#7).
3. Runtime small/mechanical: bucket local remainder, sleeper deadline
   cache, vec.c presizing, exact-size reserve (#8).
4. QosApp/Builtin product width + plain-RV32 bump behind flags, with
   cache-aware measurement; F32 inline on RV32; I32 inline ops (#3–#5).
5. Stdlib quadratics A1/A2 + Sol decline caching (#9, #10) — small,
   local, quadratic→linear.
6. Design discussions before code: ARC lock pair, scheduler selection,
   unchecked proved-index read, raw-scalar workers.

---

## Cross-check, 2026-12-29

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
  27 Dec table update records 1,388,303. Likely from `74b62fa`'s RV32
  codegen; not bisected.
- **The 28 Dec heap regressions were a measurement effect.** Run in
  sequence, cheaper RV32 pair/record loops left fewer recycled slots for
  later kernels (sequential `word32` heap32 523,328; isolated 196,608).
  `7118f94d` isolates each kernel in a fresh actor.
- **Persistent `Vector.get` is a C call even on hosted RV64**
  (`fpr_g_Vector_x2eget_call2` in the `indexed` loop). `Vector.Lin.get` has
  a guarded inline read (`compiler/Codegen/VectorRead.hs`); giving the
  persistent `Vector.get` the same read, and strength-reducing `i % 64`
  when the length is known, is a separate win from the RV32 gates in #4.
- **Hosted `I32`:** the `word32` loop on x86-64 calls `fpr_g_I32_+_call2`
  twice and `fpr_g_I32_truncN_call1` once per iteration. Raw Builtin
  already has inline wrapping adapters
  (`compiler/Codegen/Target/RV/ScalarAdapters.hs`) that #5 could reuse.

Not checked by the cross-check: the runtime scaling tails (#8), stdlib
asymptotics (#9), Sol items (#10), and most of the trade-off list. Not run:
native AArch64 or board runs, a stable actor-latency figure, QOS images,
and a bisect of the `built` RV32 rise.
