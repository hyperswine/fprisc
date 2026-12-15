# Traversal helper implementation and measurements

15 December 2026 · Local macOS arm64 · FP-RISC 0.24.0-dev based on `06676db3`

The [review](2026-12-15-TRAVERSAL-HELPERS-REVIEW.md) led to six changes.

1. `std/listcore` owns reverse onto a suffix. The 18 identical workers, the
   equivalent game worker and List's worker delegate to it. Existing names
   remain callable. Result can use it within the core layer. Both collection
   entry points use traversal with an identity callback. The first error ends
   the walk. The separate `oks` operation continues through errors.
2. Inference substitutes type and row variables in one simultaneous walk.
   Freshening and skolemization still generate their own substitutions in
   the original order. Tests cover nested open records, evidence IDs and an
   incorrectly general signature.
3. `List.mapAccum step initial xs` returns (final state, outputs), with one
   output per input in left-to-right order. Live uses it to match static
   fragments to dynamic slots. `List.foldWhile` accepts `Continue state` or
   `Stop state` and returns the state at the first stop or at exhaustion.
   Live replay stops at the first bad journal entry. Both walks have checked
   structural measures. Tests thread a linear token, reject captured tokens
   and check lengths through 50,000 elements. The tuple's list length is a
   tested invariant. The current size language cannot express a bound on
   just that tuple component. Neither operation has a closed WCET claim.
4. Word and line scans share their boundaries with the streaming folds.
   A finalizer lets the native optimizer build a list in order. Moving the
   reverse outside the scanner cost an additional 9.6 MB on this workload.
   The existing byte and CRLF rules, fuel and initial accumulators are covered.
5. Forward range fusion inspects the checked wrapper, closure capture,
   reverse helper, endpoint checks and exact ascending loop. It no longer
   depends on a particular hash. The test inspects main's IR for the real
   library, an equivalent copy with a different hash, and a callback shifted
   by one. Only the last retains the input range. All runs print 1, 2, 3 in
   that order followed by the same list.
6. The termination checker admits a complete unguarded map of a measured
   list when the worker demonstrably applies its callback only to successive
   heads. The missing argument must be the recursive callee's final measured
   parameter. Captured expressions are checked separately. Four clientcalc
   walks now use map. Escaping callbacks and a fake map that reconstructs a
   parent still fail. This rule does not generalize to arbitrary higher-order
   functions.

## Matched workload

Use [the benchmark](../tests/bench/traversals.fpr) with the same rebuilt
compiler and two std trees, the original from `git archive 06676db3 std`
and the working tree. Set FPR_HOME and FPR_PATH to each root, with core,
machine and runtime available in both. Run the same file from each root.
One warmup precedes each median. Native timing covers the compiled process
with cost probes enabled. Sol includes launch, checking, execution and GC.
The two allocation columns measure different runtime layers.

| Mode | Runs | Original median | Revised median | Original bytes | Revised bytes |
|---|---:|---:|---:|---:|---:|
| Native process | 7 | 22.42 ms | 22.84 ms | 39,305,168 | 39,305,168 |
| Sol process | 3 | 2,392.98 ms | 2,701.17 ms | 9,455,937,208 | 9,724,484,408 |

Both print `(0, 160, 20000400000)` for 0, 8 and 100,000 elements. This
combines captured callbacks, early and late failures, and UTF-8 text.
It excludes Live rendering and replay. The original indexedMap and find
workers remain because replacing them increased combined native allocation
by another 3.2 MB. Sol took 12.9% longer and allocated 2.8% more in the
host heap. The follow-up below isolates that overhead. These small samples do not establish a general speedup.

```sh
FPR_COST_PROBE=1 fpr build traversals.fpr -o trial
(ulimit -s 2048 && FPR_COST_REPORT=1 ./trial)
fpr sol traversals.fpr +RTS -K2M -s -RTS
FPR_TYPED_IR=dump fpr compile --system=posix --stack-report traversals.fpr trial.s
```

The native list-building worker frames stayed at 144 bytes for lines and
112 bytes for words. The specialized loops call the string primitives
directly. Both variants completed with the stack limits above. Those limits
cover the process stack and GHC thread stack respectively. They do not
measure peak VM or segmented stack use.

## Focused validation

Run the InferenceEvidence, TypedTrmc and TypedProgram Cabal suites and
the traversal-fusion, std-shared, std-contracts, std-layers and stdcheck
Sol checks. All passed locally. The last check retained 11 known failures
out of 85, and all 142 declared bounds held. Native foundation, string,
parse, clientcalc and liveturn matched their golden outputs. The new
conformance cases were checked on native and Sol. The full clientcalc
golden imports hosted APIs unavailable in Sol, so the shared recursive
tree case exercises the same proof there.

## Sol follow-up on 15 December

The 12.9% gap reproduced. A warm empty trial took 24 ms for each library.
The control (indexed map and sum) took 318 and 314 ms. The extra work
showed up in words, lines and result collection. In `fpr sol --asm` the
specialized Result collector calls a function containing only `Ret 0`.
The string scanners call a function containing only `TailCall "Cons" [1,0]`.
The old VM constructed register maps for those calls and looked up long
generated function names on every recursive iteration.

[Sol.VM](../sol-vm/Sol/VM.hs) now uses a fresh array of `fnSlots` per entry,
with explicit unwritten slots and strict writes. No frame is recycled.
At execution time it resolves one-instruction identity and permutation
wrappers, and links self tail calls when the function cannot use the
memoization table. Each bypassed entry still charges fuel. Scripts share
the immutable linked instructions across attempts and statements.
Debugging uses the original instructions. The on-disk programs and
`--asm` listings remain unlinked.

### Warm end-to-end measurements

On the same arm64 Mac, use the workload and RTS options above. Use separate
roots for the old and shared std trees. Keep a copy of the pre-fix executable
and set FPR_HOME and FPR_PATH explicitly for each run. Alternate forward and
reverse order, discard one warmup per combination and report the median of
five measured launches per combination. Values below
use decimal MB and the RTS maximum residency sample.

| Interpreter | Library | Median ms | Allocated MB | Maximum residency MB |
|---|---|---:|---:|---:|
| Original | Original | 2,370 | 9,455.8 | 165.7 |
| Original | Shared | 2,703 | 9,723.2 | 166.1 |
| Updated | Original | 1,529 | 3,287.2 | 172.4 |
| Updated | Shared | 1,537 | 3,287.5 | 172.6 |

After moving linking outside the statement loop, another five warm launches
per library gave medians of 1,562 and 1,584 ms. The shared helpers were 1.4%
slower in that repeat with overlapping times. Total allocation dropped by
66% relative to the original VM running shared helpers. Maximum residency
rose by about 6.5 MB. These are host heap measurements, not process RSS.
All runs returned the original tuple.

[SolFrames](../tests/SolFrames.hs) compares ordinary and linked instructions
for zero-slot functions, branches, unwritten registers, argument order,
partial application, wrong arity, table eligibility, fuel and 100,001 tail
transfers. A local copy of the Sol differential harness ran the original
and updated executables with the same typed lowering on 28 fixtures. They
agreed on outputs, exit status, diagnostic category, generated files and
normalized assembly. All three deliberate differences were detected.
