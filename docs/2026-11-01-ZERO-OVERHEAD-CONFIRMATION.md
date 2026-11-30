# Zero-overhead core: independent confirmation and the List/SIMD boundary

Date: 1 November 2026. Kind: analysis; changes no compiler behaviour.
Base: main `ab50224`. This page independently confirms the direction of
[the unboxing proposal](2026-11-01-UNBOXING-ZERO-OVERHEAD-PROPOSAL.md) and
[the zero-overhead follow-ups](archive/2026-10-31-ZERO-OVERHEAD-FOLLOWUPS.md)
against the source, and adds one correction to the natural wish-list:
**fusion, not SIMD, is List's zero-overhead tool.** It is the design
companion for starting the proposal's B1 (list fusion).

## Confirmed against the source

1. **There is no dispatch overhead left to remove.** The language has no
   type classes or dictionaries; operators resolve by operand type and the
   specializer monomorphizes (`compiler/Compile.hs:391`,
   `compiler/Infer.hs:943`). Polymorphic functions compile once over
   tagged words (`compiler/Mono.hs:1-3`); specialization clones over known
   callbacks (`compiler/Core/Typed/Specialize.hs:2-4`). What remains is
   *representation* cost — tagging, boxing, the uniform word ABI at
   polymorphic boundaries — not indirection. "Monomorphise everything" is
   therefore already half-true; the missing half is type-directed
   representation, the proposal's C2.

2. **"Unbox by default, box when needed" and "monomorphise everything"
   are one feature, not two.** An unboxed `List Int` cell and an unboxed
   `List a` cell are different layouts; the latter cannot exist without
   per-type code or runtime type information. So default unboxing is
   exactly budgeted type-directed monomorphization with a uniform fallback
   (C2), not a cheaper step that can land before it. The proposal's
   ordering — representation-neutral transforms first, C2 last with its
   own ABI revision — is correct for this reason.

3. **The strict language makes this tractable.** No thunks, so no
   laziness-driven boxing; the entire problem is value representation.
   The unconnected pieces the proposal lists exist as described:
   `Representation.hs` infers representations whole-program for the
   standalone ARC ABI and rejects representation-polymorphic code;
   `Workers.hs` gives private unboxed worker conventions with one
   fixed-width constructor parameter per function.

4. **The warn-on-fallback channel already exists.** Vector fusion reports
   every declined fusion with its reason
   (`Core/Typed/Fusion.hs:22-28`, `renderNote`: "vec note: ... is NOT
   fused: ... -- the two passes run in order"), surfaced through
   `--remarks`. List fusion should emit the same notes; no new warning
   mechanism, no new user-facing surface.

5. **The measured headroom is real and fusion-shaped.** The proposal's
   benchmarks (x86-64, 15 interleaved runs,
   `bench/2026-11-01-unboxing.json`): `range |> sum` at 11.8 ns/element
   against 1.4 for the explicit loop; `map` three cells per element;
   GHC -O2 fuses the same pipelines to zero allocation. B1's ceiling is
   measured (`loop_sum`), not extrapolated.

## The correction: SIMD does not transfer to List

The wish-list item "apply the same fusion rules and auto vectorization and
SIMD to List by default, with fallback" splits into two very different
propositions:

- **Fusion: yes.** Producer/consumer fusion of the std list combinators
  is semantics-preserving, representation-neutral, and reuses the vector
  pass's effect-order evidence. This is B1.
- **Auto-vectorization/SIMD: no, not on the cons representation.** SIMD
  requires dense, contiguous, homogeneous elements. A cons cell is a
  pointer-chased heap node (48 B today: 8 B header, 2 tagged words, 32 B
  rounding, 16 B preheader — proposal, "Representation today" and
  "Evidence"). There is nothing to vectorize in place; a gather into a
  dense buffer is a full extra pass that only pays off under heavy
  per-element arithmetic, at which point the program is a Vector program
  written with lists. Making `List` chunked or array-backed to enable SIMD
  (proposal B4) breaks O(1) cons and persistent sharing — a semantics
  change to every list in every program — and the proposal already rejects
  it as a default.

The useful bridge is the proposal's B5 taken one step further: when a
*fused* pipeline is a known-length, single-consumer dense computation, its
fused body may lower onto the existing vector kernels where profitable.
That is an internal lowering choice inside B1's output, invisible to
users, and it keeps SIMD where the representation supports it.

## What is genuinely irreducible

Checked-arithmetic trap checks, fuel ticks for cooperative scheduling, and
the tagged-word ABI at actor/FFI/hot-reload boundaries are semantics, not
abstraction overhead; "zero overhead" for the core means removing
everything else. The proposal's 52-instruction fold loop shows how much of
the current cost is removable: the 17-instruction `Nil` test, the double
tick, tag/untag churn and the redundant allocations are all pure overhead.

## Consequence for B1 (landed)

List fusion proceeds as the proposal's phase 3 item B1, pulled forward:
fuse the std producer/consumer combinators (`range`, `map`, `filter`,
`fold`, `sum`, `length`) at typed-core level, behind `FPR_NO_LIST_FUSE`,
with `FusionSafety` effect-order evidence and per-decline remarks,
gated on zero-allocation fused pipelines (`list_sum/map/filter` allocs = 0)
and byte-identical output/trap behaviour against the unfused build, except
for `Core.FusionPolicy`'s documented Int-overflow report reordering when both
executions overflow. That policy does not permit changing success into failure:
the `foldRange` endpoint discrepancy was fixed in the
[2 November limit addendum](2026-11-02-LIST-FUSION-TRAP-SAFETY.md#addendum-2026-11-02-later-foldrange-at-the-int-limits).
No representation change, no SIMD, no new language surface.

### Status

B1 is implemented; see [2026-11-01-LIST-FUSION.md](2026-11-01-LIST-FUSION.md)
for the pass, its regression evidence and measurements. Follow-up checks:

- **Differential sweep.** Building every host-buildable program under
  `tests/`, `tests/bench/unbox/`, `examples/` and `examples/ideal/` with and
  without `FPR_NO_LIST_FUSE=1` gave identical exit code, stdout and stderr for
  all 101 programs that build on the host (40 more fail to build identically
  in both modes: bare-metal and device targets). One nominal difference was
  an `elapsed_us` timing line. The sweep compares behaviour, not whether
  fusion fired, so it is a no-regression check rather than coverage evidence.
  It did not catch a let-float defect that the Base suite did (a floated
  single-use producer substituted into a match scrutinee made
  `tests/base/taskfailure.fpr` fail typed-core verification); that is fixed
  and pinned in `tests/check_list_fusion.py`.
- **B5 bridge (fused pipeline onto the vector kernels): measured, declined.**
  For N = 1M, `Vec.fold` over `Vec.range` took 43.3 ms against 36.6 ms for the
  fused List sum (31.3 ms after the scalar-worker tick fix in the List-fusion
  doc), and `Vec.map` 59.4 ms against 47.3 ms for the fused List map. The
  vector path has to materialise an N-word column, which the fused loop
  avoids entirely, so lowering fused pipelines onto the kernels is not a
  default win. Revisit only for pipelines whose input is already a dense column.
- **Closed:** fuel-tick batching in specialised loops
  ([record](2026-11-02-TICK-BATCH.md), `Core.Opt.Ticks`).
- **Still open:** representation work (C2).
