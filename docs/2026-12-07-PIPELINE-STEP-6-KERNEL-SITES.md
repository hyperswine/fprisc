# Pipeline consolidation, Step 6, slice 6m: vector kernel sites on the typed plan

7 December 2026. Branch `pipeline-consolidation`. Thirteenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6l](2026-12-06-PIPELINE-STEP-6-MAP-LOOKUPS.md).

## Result

- A function that calls a vector kernel (a fused `Vec.map`, `Vec.fold` or
  similar that the vector planner turns into one specialized loop) is now
  lowered from its typed plan. Until now such a function was kept on the
  erased lowering: the census called it "optimized", because the Core
  emitted (with `$vkernel:` calls in place of the vector operations) was
  not the Core the plan stands for.
- `Codegen.LowerTyped.kernelPlan` gives the plan the kernel sites. At each
  plan node it asks an oracle whether the node's Core is a site. If it is,
  the node becomes a call of `$vkernel:SYMBOL` whose arguments are the
  plan nodes that stand for the site's arguments. `Rewrites` has a third
  field, `rewriteKernels`, which holds the oracle and is `Nothing` by
  default.
- The oracle is the vector planner itself (`vecSpec`), with the same
  float rule the emission applies. So the plan names the same kernels the
  emission emits, from the same decisions. It is asked in
  `Codegen.nativeSelect`, where the planner's inputs (checked callback
  kinds, the unit's program) are known. Typed lowering
  (`Compiler.Native.TypedLowering`) runs earlier. So it now also hands
  over `loweredAgain`, a way to lower each typed function again with other
  rewrites and primitives, and `nativeSelect` uses it for functions that
  have sites (`kernelTyped`).
- Such a function stands when its plan, lowered again with the sites,
  stands for the Core with the sites. The checking mode
  (`FPR_TYPED_LOWER_CHECK=1`) compares the plan with the reference Core
  after the same sites are made (`boundaryOf`).
- posix corpus:
  - functions lowered from erased Core: 76 -> 58;
  - functions kept as "optimized": 16 -> 0.
- The five programs that had them now have no function kept off the typed
  path: `examples/ideal/buffer` (3), `examples/swarm` (7 kernels; 9
  functions lowered from erased Core and 2 kept for a worker), and
  `tests/base/intovf` (1), `vecshape` (3) and `pipeline/vec_callback_kinds`
  (2).
- The emitted code does not change, so codegenRev stays at 286.

## Verification

- `make unit-tests`: all 59 suites pass. `LowerTyped` has a new check on
  `Vec.map double (Vec.map inc v)`. With the sites its plan becomes
  `$vkernel:k.double [$vkernel:k.inc [v]]`. Without them it keeps
  `Vec.map`. The typed lowering equals `Lower.lowerFn` of the same Core
  with the kernel primitives.
- posix corpus against slice 6l: all 151 programs byte-identical, 0
  failures.
- QOS corpus against slice 6l: all 161 programs byte-identical, 0
  failures.
- `FPR_TYPED_LOWER_CHECK=1` on the five programs: no planning
  disagreements.
- Sol checks: 50 run, 0 unexpected outcomes. `compile-budget` passes, as in slice 6l: pos1 75.58 GB (+9.5%), hello 2.61 GB (+5.4%), std-live 10.47 GB (+8.4%).

## What is left off the typed path

The 58 functions lowered from erased Core on the posix corpus, and those
kept because they call an erased worker, belong to three families:

- Owned maps (`Reuse.ListSpine`'s `mapown` walkers, loops, entries,
  regions and their cycle twins): `tests/std/map`, `hashmap` and
  `ownedmapfold`, `examples/ideal/report`, and the `treemap` benchmark.
- List spines (`spine`, `spineE`, cursors): the `sim` benchmark.
- The list-literal return twins of `stopSource` in `std/browser`, which
  answers `[a, b, c]` (attach, sync and syncHost in `printers` and
  `printer-host`). Typed product returns do not yet treat a non-empty list
  literal as a `Cons` product.

After them come the deletions: `PairReturns`, `Reuse`, `Core.Opt.Pipeline`
and the plan-comparison scaffolding; ARC in LowerTyped; the erased
lowering entry.

## Record-column planning and kernel identity, 2026-12-07

Map, filter and fold now share the traversal that replaces a row projection
with a column parameter. It records the row shape needed to justify a tag
test and refuses a callback that lets the whole row escape. Maps can also
project a captured record. Composed maps must agree on their intermediate
shape and width. Substituting the inner output fields simultaneously keeps
their column numbers intact, including when a map swaps columns. A recursive
composition declines specialization.

Code generation revision 293 distinguishes different specialization plans
for a single operation and source function. In the conformance fixture
`record-capture-layouts`, both maps call `shift`, but the extra leading
field in one capture changes the offsets of the two fields it reads.
Revision 292 emitted one implementation and the executable panicked. Each
call must return 814. Equal plans continue to share an implementation.

The planner still synthesizes the projected callback bodies in erased Core,
and the checked caller still consults the vector planner during lowering.

Against revision 292 at commit `51c4c904`, the root and imported assembly
matched byte for byte for five existing fixtures on each of x64, A64, RV64,
RV32 and QOS Portable qa64mac. The separate `vecwide` fixture was refused
by both compilers for copying a linear message. The capture-layout regression
emitted two kernels on all five targets and returned 814 twice on the host.
The 31 native conformance cases and the KernelIR, LowerTyped and
TypedCallbacks suites passed.

A matched cold pos1 compile allocated 70,123,853,608 bytes versus
70,123,832,120 before. GHC sampled 608,483,520 peak live bytes versus
608,484,472. All 50 imported assembly units matched and the root differences
were confined to static byte directives. This change leaves the earlier
whole-program memory investigation open.

## Shared callback admission

Ordinary map, filter and fold sites now share a per-unit table of checked
callback plans. Its key contains the operation, callback, capture count and,
for a captured record map, the known tuple layout. The lookup keeps the
runtime arguments and lexical scope of the current call. The typed and Core
representations can therefore use different binder names without duplicating
the callback analysis. Map kernels take their capture convention from the plan.

The kernel-site walk produces generic-tier notes from its admission decision.
This removes the separate diagnostic traversal, which previously planned the
same site again and consulted a different set of imported functions.

Compared with `25004aac`, seven fixtures on each of AArch64, x86-64, RV64,
RV32 and QOS Portable qa64mac gave 30 byte-identical root and imported
assembly results and five matching existing `vecwide` refusals. LowerTyped,
KernelIR, CorePipeline, TypedCallbacks and all 31 host conformance cases
passed. CorePipeline covers caller-local renaming and shadowing.

Revision 295 removes the erased caller inventory for checked native functions.
Kernel admission now runs on the checked call with its parameters in scope.
The [caller validation](2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md#checked-vector-kernel-sites)
records the captured pipeline that changed as a result. Projected callback
bodies used by record kernels still have their own lowering.

## Shared native callback inlining

Revision 296 removes the kernel builder's private CFG inliner. Kernel sites
now emit a call to the private callback symbol. The ordinary native inliner
splices eligible bodies into the original call sites, preserving join values,
tail transfers and fuel charges. Both ordinary and tail-call inlining share
the same block copier. Scalar, fused, record and layout kernel builders also
share their verification and simplification sequence.

The InlineCalls regression exercises consecutive calls to a branching callback
on both word widths. InlineCalls, KernelIR, LowerTyped, Placement and NativeStack
passed, as did all 32 native host conformance cases. On each of RV32 and RV64,
QEMU ran 700 scalar cases, a division-by-zero trap and 1,500 record cases.
The record oracle checks simultaneous updates, captured callbacks and opaque
unread cells across 9-, 64- and 300-column filters. Record projection itself
still constructs specialised callback bodies before this shared inliner runs.

## Native emission of shared callbacks

Each compilation unit emits a private callback once for each distinct converted
CFG. The key includes the converted calls themselves, since closure membership
can change a local call to a private generated call. Each kernel still checks
the resource reports of its own dependencies and reports its own refusals.
Generated kernels now add their entry obligations in the common kernel builder.
Placement and selection use the same ordered entry-check plan.

Compared with `72bbdee6`, seven fixtures on x86-64, AArch64, RV64, RV32 and
QOS Portable qa64mac produced 30 byte-identical assembly results (including
imported units) and five matching linear-send refusals. The comparison also
checked kernel selection diagnostics.

## Column callbacks use ordinary function emission

Revision 297 removes the separate erased-function lowering call for record
maps, filters and folds. Column admission now returns a native expression
plan and its called functions. Composition substitutes the input columns
simultaneously on this plan. The kernel emitter binds each generated entry
through the same parameter and body lowering used by checked source
functions. An operator defined by the program is retained as a dependency.
An operator shadowed by a local cannot enter the arithmetic fragment.

Seven fixtures across five targets yielded 30 identical root/imported
assembly comparisons against 7713ae56 and five matching refusals. The
independent RV32 and RV64 oracles each passed 700 scalar cases, 1,500 record
cases and the division-by-zero check. All 32 native conformance cases passed.
QEMU passed the ARC ownership check and returned 9 for the 624-byte heap,
448-byte stack static-arena sequence. A fresh macOS ARM64 QOS Portable host
built from the local 406693a checkout ran a 24.297 hello.qa and returned 55.

On a cold AArch64 swarm compile, all 19 imported assembly files were
byte-identical. The only differences in the root assembly were 102 embedded
interface strings changing from g296 to g297. GHC allocated 11,276,178,664
bytes versus 11,275,882,696 before, with one run per compiler. All 61 Cabal
suites passed. The compile-budget gate passed for hello, std-live and pos1
on GHC 9.8.2 macOS ARM64.

Column selection still examines the source callback through Core. Revision
298 subsequently removed projected signature inference, including for open
rows. See [Step 4 retirement](2026-12-05-PIPELINE-STEP-4.md#retirement-in-compiler-revision-298).

## Revision 300. Preserve checked operands during kernel selection

The checked and ARC ownership inputs now share one scoped traversal for
selecting kernel calls. It asks the planner for operands from the input
tree and publishes each kernel after its operands. Previously the checked
path erased an application and searched its subtrees for the first one
whose erasure matched each argument. That could substitute a source call
to an overloaded equality function for an integer pattern test. A regression
uses both expressions as captures in the same call and checks their order
and identities. A second regression checks that a user-defined Vec.map
survives inside Vec.fold while the primitive map still fuses.

Against dea84536, 30 builds across five native targets produced identical
assembly, with five matching refusals. All 61 Cabal suites and 32 native
conformance cases passed. All 23 AArch64 pipeline corpus entries matched
after normalization of embedded compiler revisions. The independent RV32
and RV64 kernel oracles, RV64 ARC stress fixture, static-arena sequence and
the QOS checkout sweep at 406693a6 passed. Callback body analysis for
column layout and the upstream ARC ownership transformation still read Core.

## Revision 303. Fusion follows resolved callback calls

Mixed vector pipelines and writeback folds now check the call graph recorded
during scalar projection. The separate fusion-safety traversal over erased
Core is gone. An operator such as `+` can name a user function. If that
function divides, interleaving it with another stage can change which element
fails first. Both forms of fusion now follow the user definition. Recursive
stages and explicit failures also keep their original order. A projected
failure lacks the provenance needed to exempt a generated unreachable arm.

The new planner regressions cover shadowing, recursion and explicit failure.
Against 96c91788, the five-target matrix produced 45 byte-identical builds
and five matching refusals. Of 23 AArch64 corpus entries, 17 matched exactly
and six changed only in the encoded interface revision. All 61 Cabal suites,
32 native conformance cases, the RV64 vector reduction, ARC stress, static
arena execution, QOS checkout sweep and compile allocation budgets passed.

## Revision 304. Named scalar callbacks use their checked definitions

The native compiler prepares each checked function once per emission. Scalar
kernel admission, call-graph analysis and native lowering all use that prepared
body, including for a callback defined in another artifact. The declared arity
and checked raw-word signature must agree with the body. A missing requested
owner fails explicitly. An unsupported scalar body declines specialization.

A regression passes the planner a record-shaped import template and a checked
integer callback. The checked body determines scalar eligibility and whether
the kernel uses SIMD. A second regression checks that an integer pattern test
retains its built-in equality even when the program declares its own equality
function. The Core input still serves the ARC ownership program and the
record-column transformations. Both input forms use the same scalar admission
rules for calls, arity, dependencies and fusion safety.

Writeback fusion now checks the map callback's input and result kinds against
the element consumed by the fold. If that signature is absent or incompatible,
the fold keeps the map as its operand. Previously only the fold callback's
signature was required.

Against b915e78e, 45 builds across five native targets had identical assembly
and five retained the same refusal. In the 23-entry AArch64 corpus, 17 matched
exactly and six differed only in the encoded interface revision. The vector
simulation benchmark and swarm example also differed only in that revision.
The independent RV32 and RV64 execution oracles each passed 700 scalar cases,
1,500 record cases and the division trap. All 60 Cabal suites, 32 native
conformance cases, RV64 vector reduction, ARC stress, compile budgets and
the QOS checkout sweep passed. Static arena execution passed at 624 heap
bytes and 448 stack bytes. Reducing either by 16 preserved the image and
admission receipt and returned the expected refusal.

## Revision 305. Record kernels use checked callback bodies

Record maps, filters and folds now use the same callback definitions as
scalar kernel admission. This includes helpers expanded inside a field and
both sides of a composed map. The compiler uses the prepared parameter keys
to distinguish row reads, captures and local bindings. Import declarations
still supply arity and layout evidence. The explanatory message for a declined
map also inspects the checked body. ARC converts its ownership-instrumented
callback into the same expression representation at the planner boundary.

The import regression gives the outer callback and its helper misleading
record templates. The emitted plan takes the helper's checked shape and
swaps its two columns. Replacing that checked definition with an unsupported
body declines the kernel. Strictness regressions cover an unused division,
a division used in only one branch and an equal-arm conditional with a
trapping test.

A product tag test can have a known Boolean result while its scrutinee still
requires arithmetic. The particle simulation exercises this case in its
bounce helper. The map retains the native column loop and performs the
required tests before writing the first field.

On the macOS ARM64 host, eight interleaved timed runs per compiler of the
20,000-particle, 2,000-step benchmark produced identical totals. Median
elapsed time increased from 0.2316 seconds at b491ccd4 to 0.2755 seconds
(19%). The first output field now evaluates guards that field computations
also need. Sharing those evaluated conditions across fields is open
performance work. Swarm retained its record kernel and changed only in the
encoded interface revision.

All 60 Cabal suites, 32 native conformance cases, the compile allocation
budget and the QOS checkout sweep passed. In the five-target comparison,
45 builds emitted identical assembly and five retained the same refusal.
Of 23 AArch64 corpus entries, 17 matched exactly and six changed only in the
interface revision. Independent RV32 and RV64 execution each passed 700
scalar cases, 1,500 record cases and the division trap. RV64 retained the
vector reduction, passed ARC stress and returned 9 for the static-arena
sequence. Lowering either its 624-byte heap or its 448-byte stack by 16
bytes refused admission and preserved the ELF and receipt.

## Shared decisions in record maps

The particle callback tests each axis to decide which bounce branch to
take. Its strict product-tag checks evaluated both decisions before the
first field. The projected position and velocity then evaluated the same
tests again. A record map can now pass a branch number from a strict test
to each field that follows the same conditions. The test still runs at its
original position, including a potentially trapping division. Checks that
call a user-defined function retain their original evaluation. All outputs
are computed before the first store.

On macOS ARM64, the 20,000-particle, 2,000-step benchmark took a median
0.2756 seconds at 2be76fd5 and 0.2077 seconds with shared decisions, a
24.6% reduction. There were two warm-up runs and eight measured runs per
binary, alternating which binary ran first. Timing followed completion of
the validation jobs. Every run produced sx 9937553640, sy 8894573990 and
energy 15698497480.

An independent C oracle exercised 1,764 combinations of positions and
velocities on each of RV32 and RV64 under QEMU. A separate two-field map
skipped a division by zero on the untaken branch and trapped before either
column changed when the branch was taken. Both targets also passed the
existing 700 scalar and 1,500 record cases. All 60 compiler suites, 32
native conformance checks, the compile budget and the QOS checkout sweep
passed. Across five targets the existing comparison fixtures retained 45
identical assemblies and five expected refusals. The RV64 ARC and static
arena images ran with unchanged loadable bytes and admission limits.

### Retiring erased call sites

Native kernel selection, fusion, refusal diagnostics and scoped traversal now
consume lowering-plan expressions directly. The erased-Core site instance and
its planner entry point were removed. KernelIR and CorePipeline construct
typed call sites, including bound operands and imported callback bodies.
LowerTyped exercises selection under binders and immediate reapplication of
a saturated call. Ownership-instrumented callback definitions still enter
through the existing scoped conversion before analysis.

Compiler.VectorABI supplies the operation names and callback arities used by
the planner, admission checker and boxed stage fallback. The fallback still
calls the direct C map, filter and fold entries. Layout-changing maps use
the same boxed HAL symbol convention as ordinary foreign declarations and
the string, vector and node-access paths. KernelIR independently checks the
direct C fallback symbols and signatures.

### Callback evidence during native emission

After converting a callback to the kernel ABI, the compiler builds one SSA
summary for that converted body. Kernel admission reads its boxed argument
and result types, the verifier checks its instructions and edges, and native
emission consumes the same summary. Private callback emission is shared only
when the complete converted functions agree. A closure can change a direct
call from a local entry to a generated entry, so its source name alone cannot
identify the code to emit.

Disabling pipeline inlining still verifies the converted callbacks and their
interfaces. Only the splice into the kernel is disabled. KernelIR exercises
this distinction with a callback whose arity disagrees with its stage.
