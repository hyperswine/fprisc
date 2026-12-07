# Pipeline consolidation, Step 7 slice 7a: shared function summaries

7 December 2026. Branch `pipeline-consolidation`.

## The problem

The SSA passes each worked out the same facts about a function for
themselves. `Codegen.ControlFlow.analyze` (successors, predecessors,
reachability, dominators) and `naturalLoops` were called from the verifier,
the range pass, loop motion, raw-Int versioning, the string scan, tick
placement and several simplifier passes. The simplifier's driver verified
each pass's result, which analyzed it, and the next pass analyzed the same
function again. The program-level pass that drops phantom region checks
analyzed every function once per round of its fixpoint. Nothing said when a
fact was still good after an edit; each pass just started over.

## What changed

`Codegen.Summary` holds the facts of one function:

- `summaryFlow`: successors, predecessors, reachability, dominators;
- `summaryLoops`: natural loops with their preheaders;
- `summaryCyclic`: a cycle reachable from the entry.

A `Summary` is made only by `summarize` and `carry`, and every field is
lazy, so a consumer that reads nothing pays nothing.

Invalidation is explicit and checked. A pass answers a function; the driver
hands it to `carry` with the summary the pass started from. These facts
depend only on the function's shape: its entry, its blocks in order, how
each block ends and where it goes. `carry` compares the two shapes. The
same shape keeps the facts; any other shape drops all of them. No pass
asserts that it preserved anything.

Consumers, each with an entry that takes a `Summary` (the old `Fn` entry
stays and summarizes):

| Module | Entry |
|---|---|
| `Codegen.Verify` | `verifyFnWith` |
| `Codegen.Interval` | `dischargeWith` |
| `Codegen.LoopOptimize` | `moveInvariantsWith`, `moveViewsWith`, `carryRawWith`, `carryRawI64With` |
| `Codegen.RawInts` | `versionRawIntsOn` |
| `Codegen.StringScan` | `versionScanWith` |
| `Codegen.Placement` | `placeTicksWith` |
| `Codegen.Simplify` | every pass is `Summary -> Fn`; `sharePureAcrossBlocksWith`; the phantom-region pass reads each function's summary |

The simplifier's driver carries one summary through the pass list, so the
verifier and the next pass read the same facts, and the per-function
summaries go on to the program-level pass. The simplifier's own `hasCycle`
is gone (`summaryCyclic`).

## Checks

- `tests/Summary.hs` (new suite): after every simplification pass, on four
  policies, the carried summary equals a fresh analysis of the function it
  holds; an edit of instructions alone keeps the facts; another entry drops
  them. 61 unit suites pass.
- Code is byte-identical to slice 6t on the posix corpus (151 programs),
  the QOS corpus (161) and `examples/pos1.fpr`. `codegenRev` stays 290.
- pos1 compile allocation: 71.05 GB (6t: 71.46 GB, down 0.6%).
- Sol checks, which include the stack and heap budget admission checks:
  see the commit.

## Not in this slice

- Facts that depend on instructions (definitions, uses) are still built by
  each pass. They would need a second tier that any edit drops.
- `Codegen.nativeSelect` still verifies the whole program before and after
  simplification without the summaries; `Codegen.Split` and a few inner
  steps of the simplifier that analyze a function they have just rebuilt
  still call `analyze` directly.
- Effects were already one table (`Codegen.IR.opEffect`). Stack and heap
  admission (`Codegen.Stack`, `Codegen.Heap`) work on frames and
  equations after selection and are unchanged.

## Follow-up on operand uses

The simplifier and loop parameter cleanup now read operand multiplicity from
the function summary. Counts include terminators and repeated operands.
Instruction edits invalidate the counts even when the flow shape survives.
Summary tests compare counts with independent enumeration after edits.
Summary and TypedIR passed. A cold POSIX compile of `examples/pos1.fpr`
produced identical root assembly and 50 identical assembly units. Heap
allocation fell from 70,702,003,304 to 70,364,914,448 bytes.

## Native selection, entry splitting and scheduling checks

Native selection now carries summaries from initial verification through
inlining, simplification, entry splitting and final width verification.
Structural verification still checks the function being emitted, including
operand types, dominance and cross-function call signatures. A regression
changes a literal without changing the CFG and verifies that RV32 refuses it.
Branch splitting and dispatch hoisting share incoming edge counts. Conditional
branches with two edges to one block contribute two to that count.

Ordinary functions, record and scalar kernels, and map-as kernels now obtain
their ordered stack and fuel entry obligations from Codegen.Placement.
Before dropping inlined ticks, placement checks for a cycle among the
reachable blocks left after removing every charging block. The regression
uses two latches on one header. One latch ends with a tick and the other
charges before an instruction. Removing the latter tick used to leave an
uncharged cycle. Code generation revision 292 invalidates prior artifacts.

The Placement, KernelIR, LowerTyped, TypedIR and Summary suites passed.
Scalar kernel root and imported assembly matched the preceding compiler on
RV32 bare metal, RV64 POSIX, x86-64 POSIX and QOS Portable qa64mac. On pos1
all 50 imported assembly units matched. The root changed only in the
embedded code generation revision in interface strings.

On a cold pos1 compile, GHC heap allocation went from 70,371,477,080 to
70,226,138,872 bytes. Sampled maximum residency grew from 546,328,256 to
621,564,072 bytes. The larger live heap remains a follow-up for summary
lifetimes at whole-program boundaries.

## Native entry charges and selector facts

All four native targets consume exactly the entry obligations that placement
emitted. An inlined call immediately following a function entry still owes
its own unit of fuel. Previously the selectors collapsed adjacent unit ticks
at that position into a single charge. Code generation revision 294
invalidates cached native code with the old behavior.

SelectedIR exercises an extra unit tick followed by a counted tick and
checks the additional fuel slow paths in emitted AArch64, x86-64, RV32 and
RV64 assembly. Placement, Summary, KernelIR, NativeStack and HeapBounds also
passed. The host conformance run passed all 31 cases, and the record-kernel
fixture compiled for QOS Portable qa64mac.

RISC-V now shares the tagged constant and deferred-tag analysis with the
other selectors. The selector uses the SSA summary for operand multiplicity
and incoming edges. Classifying candidates walks the instruction operands
once per predicate instead of walking the whole function for every candidate.

## Cycle membership through inlining

The native inliner now takes the SSA summaries produced by lowering and
returns the summaries used by simplification. Ordinary call-site selection keeps the summary while the function is
unchanged. A splice updates the function and invalidates flow facts
when the graph changes. Callers considering the same small ARC helper can
share its cycle membership across call sites.

The summary distinguishes all blocks on cycles from cycles reachable from
the function entry. Fuel placement applies the same strongly connected
component algorithm to the graph remaining after charged blocks are removed.
The independent summary test enumerates every three-block directed graph
and compares cycle membership with paths of one to three edges. It also
checks that connecting an unreachable loop changes the entry's cycle answer.

The Summary, Placement, InlineCalls, LoopOptimize, NativeStack, HeapBounds,
CorePipeline, KernelIR and LowerTyped suites passed. Two kernel fixtures
produced identical root and imported assembly on all five target configurations
after this SSA change. The RV64 ownership fixture and the static-arena
sequence both passed in QEMU with their existing heap and stack budgets.

## SSA definitions through native selection

The per-function summary carries lazy indexes of blocks, instruction results,
each value's defining block, and operand counts. Parameters have a defining
block but no defining operation. An edit replaces those indexes together.
Control-flow facts can survive an instruction edit. Conversion folding,
arithmetic folding, raw loop versions, string scans and loop-carried values
now use the same definitions. Boolean join threading uses operand counts to
check that its parameter and predicate each have exactly one reader.

Ordinary functions and generated kernel CFGs carry the verified summary into
AArch64, x86-64 and RISC-V selection. The verifier still checks each actual
instruction, branch, operand type and definition for validity. The Summary
suite independently reconstructs the indexes after each simplifier pass and
checks that replacing a literal under the same value ID invalidates its entry.

Against `61f7dbcc`, all 51 assembly files from a cold AArch64 pos1 compile
were byte-identical. GHC heap allocation went from 69,806,052,432 to
69,667,943,848 bytes. Sampled maximum residency went from 622,287,656 to
606,837,216 bytes. These figures are one cold run per compiler.

Seven fixtures on five targets produced 30 byte-identical builds and five
matching refusals. Eight compiler suites and 32 host conformance cases
passed. Each RISC-V word width ran 700 scalar and 1,500 record kernel oracle
cases and the division-by-zero trap in QEMU. The RV64 ownership fixture
passed ARC_CHECK on a 16 KiB heap. The static-arena sequence returned 9
with a 624-byte heap and a 448-byte stack. Reducing either by 16 bytes
refused admission and preserved the published image and receipt.

A freshly built macOS ARM64 QOS Portable host ran the hello application,
returning 55 for the fold and clamp. The older local host correctly refused
the application because it required ABI 24.296 and the host used 24.268.

## Heap and stack evidence

The two native resource analyses now use Codegen.ResourceGraph to solve
strongly connected components in dependency order. The previous per-analysis
component indexes and recursive memoized walks are gone. Heap equations
sum sequential allocations and take maxima over alternative branches.
Stack equations combine retained caller bytes with the peak callee frame.
An unknown callee still prevents admission. A zero-cost cycle which calls
an allocating child has unproved heap demand, even when every local
allocation count inside the cycle is zero.

The independent stack oracle covered all 19,683 three-node graphs and the
heap oracle covered 1,728 path-expansion combinations. The new heap cycle
regression passed with both equation orders. In QEMU, the ARC stress test
passed and the static sequence returned 9 at 624 bytes of heap and 448
bytes of stack. Reducing either limit by 16 bytes refused publication and
preserved the previous ELF and receipt. The loadable bytes matched bf26c856.
The audited heap contract now includes the shared solver's source digest.

All 61 Cabal suites, 32 native conformance cases, compile budgets and the
QOS checkout sweep passed. All 23 AArch64 corpus entries matched byte for
byte. The five-target matrix gave 30 identical builds and five matching
refusals.

## Frame reservation before entry

AArch64, x86-64, RV32 and RV64 now obtain the final frame layout and the
reservation decision from Codegen.Frame. Saved registers occupy one target
word each. The ordinary layout uses two link words. A reserving entry gets
a third for the original stack pointer. Each target still emits its own
instructions for entering and leaving that frame.

The tests exercise exact aligned thresholds and a one-byte increase in
object size. The hosted AArch64 and x86-64 threshold is 32 KiB. RISC-V
uses 1 KiB on growable stacks and keeps ordinary frames on fixed stacks.
Its foreign-stack check uses the frame size *before* the third word is
added. A 32 KiB ordinary frame can therefore occupy 32,784 bytes after
reservation while remaining eligible for the existing foreign-stack path.

Against 3bdb4089, all 23 corpus entries had identical assembly. Five native
targets gave 30 identical builds and five matching refusals. All 61 Cabal
suites, the 32 conformance cases, RV64 ARC stress, the static-arena sequence
and the QOS checkout sweep passed.

### Loop entries and SSA identities

Early loop formation, mutual-tail inlining, and raw integer versioning now
build loop preheaders in one place. Early formation moves invariant arguments
out of the loop. Inlining keeps the argument slots. Raw versioning leaves the
fuel tick in the header so conditional back edges still execute it.

The function summary supplies definition types and fresh value and block
numbers to optimizers, the verifier, and target selectors. A body edit
invalidates the type and value-number facts. Block numbers follow CFG shape.
One ordered shape supplies edge multiplicities, unconditional jumps,
predecessors and successors. One traversal produces both entry reachability
and the order used by dominance analysis. The verifier still checks duplicate
definitions and their uses against source instruction order.

Against b34ab134 all 23 AArch64 corpus entries and 45 builds across five
targets produced byte-identical assembly. Five unsupported cases retained
their refusal. With early loops and string scans enabled, the string-scan
fixture also matched on AArch64, RV64 and x86-64. All 61 Cabal suites, 32
native conformance cases, RV64 ARC stress, compile budgets and the QOS
checkout sweep passed. The independent graph test enumerates all 512
three-node graphs. The static arena ran at 624 heap bytes and 448 stack
bytes and preserved the image and receipt when either budget fell by 16.

### Ordered traversal and block cleanup

The function summary retains reverse postorder alongside reachability.
Raw integer analysis reads that order. Simplification, interval analysis and
string scan now use one operation to prune unreachable blocks. Both the
assumption pass and string scan use one splice for unconditional jumps into
a block with a single incoming edge. It substitutes block parameters across
the function and preserves instruction order.

Testing uncovered an existing compiler hang when three empty blocks jump to
one another. Forwarding now retains one representative per cycle. Compilation
terminates and the generated program still loops. A regression checks that
a second simplification leaves the resulting self-loop intact.

Against d2355cd6, 10,000 generated graphs agreed on control-flow facts
and preserved return or divergence for both Boolean inputs. Another 10,000
acyclic graphs produced identical optimized functions and removal counts.
Across five targets, 45 builds produced identical assembly and five kept
their expected refusal. In the 23-entry AArch64 corpus six outputs changed
only in their encoded compiler revision. The early-loop and string-scan
fixture matched byte for byte on AArch64, RV64 and x86-64.

The Cabal run, 32 native conformance cases, compile budgets and pinned QOS
sweep passed. The two updated source digests in the RV64 heap contract were
requalified. The QEMU ARC stress image and static-arena image had identical
loadable bytes to the preceding validation. The arena ran at 624 heap bytes
and 448 stack bytes. Reducing either bound by 16 bytes preserved the prior
image and receipt and produced the expected refusal.

### Shared termination and resource evidence

Safety checking publishes its verified recursion measures. Native region
planning, contract admission and resource reporting consume that table.
The CLI and editor use the same cost program and verified result-size facts.
Mandatory contracts are checked first. An editor request solves only the
additional reachable components within its reporting budget. Parameter
shadowing no longer introduces false recursive edges.

On a refined integer identity function, the previous CLI reported zero work
and the editor reported three operations for the same compiled body. Both
now report zero for the ordinary build and three when assumption checks are
retained. The independent image-level stack and heap checks still inspect the
physical artifact.

### Stack and fuel at loop entries

The selected entry instruction carries the same stack and fuel obligations
as the SSA entry. Self-tail loop formation and shallow-frame discharge use
one split of that instruction. The stack half retains the chosen grow
wrapper and the fuel half retains the register-saving slow path. Weighted
tick placement and wrapper emission recognize the same fuel instructions.

Testing with early loop formation disabled exposed a refusal in the previous
compiler. Raw-integer loop versioning put the stack check in the new entry
and left the required initial tick in the old header. Revision 309 keeps
both at entry. An unconditional back edge charges before the jump. A
conditional back edge passes through a charging block only when taken.
Ticks belonging to inlined calls stay in the loop body. The regression
checks a five-iteration loop with two charges per iteration, as well as
taken and untaken conditional edges under the independent IR evaluator.

Against ed1829d6, the evaluator recorded six fuel events in the inlined
test before the fix and ten afterward. AArch64, x86-64 and RV64 now compile
the recursive fixture with early loop formation disabled. The AArch64
executable produced its expected output. Eighteen other target and option
combinations produced byte-identical assembly. On 20,000 generated CFGs
the fuel-batching decision agreed with the preceding implementation.
The RV64 ARC stress and static-arena images ran in QEMU, with loadable
bytes identical to the preceding images. All 60 Cabal suites, 32 native
conformance cases and the QOS build/package/run sweep passed.

### ARC primitive adapter contracts

Equality and display primitives select their physical adapter from the
representation catalogue. ARC external declarations and the interrupt verifier
read the same names and arities. The verifier still walks the lowered call graph
and applies its own allocation and interrupt-control policy.

The source verifier now respects parameters and let bindings when following
calls. A local sharing a global helper's name previously caused a spurious
visit to that helper. A local named error could also receive the static-panic
exception. The regression covers both cases, including the distinction between
a let initializer and its body, and checks the physical panic exception.

RepresentationSpecialization and CorePipeline passed. The RV64 stress image
ran under QEMU with ARC_CHECK and a 16 KiB heap. Its 41,368 load bytes matched
the earlier native catalogue build.

### Selected and final instruction streams

Register allocation and shrink wrapping now share the selected instruction
block splitter. Consecutive labels name the same block, so every alias enters
before a shrink-wrapped save. Shrink wrapping uses the shared reachability
and dominator analysis. Live interval construction consumes the block
boundaries from the same fixed point that computes instruction liveness.

Native instruction bounds and fuel weights now share final-stream validation,
block boundaries and successors. They retain their respective cost rules:
a generated call ends a safepoint segment, while its caller still charges the
instructions after the call. SelectedIR exercises conditional back-edges,
label aliases, tick order and malformed costs. AllocIR covers live ranges,
spills and the physical-register oracle.

Segment maxima, exit tails and fuel weights now use the same memoized graph
traversal. Their boundary and cost rules remain explicit. Fuel accounting
partitions each block once, replacing repeated list indexing at each tick.
A differential check against d3773f47 matched all three metrics and foreign
call counts on 4,096 three-instruction streams with branches, cycles, exits,
ticks and call-like resets. A separate straight-line block with 50,000 ticks
returned all 50,000 expected weights.

### Verification across SSA edits

A verified program records its target width, function summaries and local
call signatures. At the next compiler stage the verifier checks new and
edited functions, plus unchanged callers whose local callee has acquired,
lost or changed its signature. The simplifier shares the entry-signature
lookup across its pass checks. Kernel admission carries the verified callback
program into expansion and simplification. The reference evaluator still
compares the observed result and events before and after simplification.

Native emission always requires complete coverage. The driver now reports
scalar and kernel refusals together. The obsolete strict-mode setting no
longer creates a separate cache entry. Every target carries its native mode
directly, with an unavailable backend still producing a selection refusal.

Summary tests compare fresh and incremental validation after edits, including
an out-of-range RV32 literal and a change that invalidates an unchanged
caller. Hosted RV64 and macOS AArch64 produced byte-identical assembly with
and without IR diagnostics for the increment fixture. Differential evaluation
reported 42 for an input of 41 on both targets.

### Branch arguments and SSA value liveness

Each function summary indexes incoming branch arguments by destination and
source. Two arms that branch to the same block retain their separate operand
lists. Changing only an operand refreshes this index while preserving dominance
and reachability. Parameter forwarding and loop motion use every incoming
edge. Interval proofs and raw-integer loop versioning use reachable sources.

Register-pressure estimation and raw-integer loop versioning now use the same
backwards SSA value-liveness analysis. A region supplies its blocks and the
values it tracks. Each block's definitions and upward-exposed uses are
computed once per analysis, before the fixed point propagates successor uses.

### Typed dependencies and result-size evidence

Typed traversal distinguishes global values, calls, joins and retained
closures. The callback catalogue keeps the full dependency graph, including
external targets. Recursive callback analysis and the region-sensitivity
check for tail recursion modulo constructors consume that graph. List and map
optimizations share the reachability calculation that installs their generated
workers. Only direct calls select those workers, including direct calls in
the arguments of a join.

Result-size proofs follow globals, calls and joins. Retaining a closure does
not execute its body. Candidate bounds and verified bounds use the same
arity-checked substitution when crossing between typed and erased parameter
names.

### Erased Core dependencies

Native import discovery, unit pruning, cost queries, region effects and cache
identity now read the same definition references. Function parameters and
local binders shadow globals. Representation annotations preserve references
to the values they wrap. The ordered free-variable query still retains
duplicate occurrences for callers that count uses.

The native and Sol paths share local renaming and transitively include the
private auxiliary bodies their emitted code needs. Ordinary imported
definitions keep their home artifact. Dependency walks visit each reached
name once, including in cyclic helper graphs. Region planning and validation
use the same receive and management primitive lists and follow their callers
through shared interfaces.

### Native unit admission and callback summaries

Every backend selects each function once. A refusal in either a function or
a requested kernel withholds the unit's assembly, static data and resource
reports. Diagnostics identify the actual refusals, including unbounded fuel
segments. The accepted environment spellings for native selection (unset,
`mixed` and `1`) share the default cache identity.

The scalar pipeline and vector kernel conversion start from the same SSA
function summary. Rewriting a callback for the generated calling convention
reindexes its operands and retains flow facts when its control flow permits.
Kernel verification still checks the converted callbacks.

### Native frames and public-entry budgets

AArch64, x86-64, RV32 and RV64 use the same sequence to verify selected
instructions, allocate registers, run the independent physical-register
check and lay out the final frame. The shallow-entry decision reads that
layout. Each backend supplies its register policy and incoming argument slots.

The compiler lowers each RV64 C export adapter once. Assembly, stack edges
and heap equations consume its ordered transfers. Public-entry budget
admission shares limit validation, entry lookup and the final byte comparison.
Stack depth and heap allocation demand retain their separate solvers.

At the closeout checkpoint, exporting `seed:public_seed` from
`examples/static-arena/word-state.fpr` on builtin RV64 gave the following
results. Each refusal returned a nonzero compiler exit status.

| Profile and check | Accepted limit | Refused limit | Measured demand |
| --- | ---: | ---: | --- |
| ARC heap | 416 bytes | 415 bytes | Two requests, 48 requested bytes, 416 arena bytes |
| ARC with `--raw`, stack | 32 bytes | 31 bytes | 32 bytes at the public entry |

For the ordinary ARC entry, both stack limits returned `UNPROVED`. Its
boxing and unboxing runtime calls have no stack bounds in this build.
