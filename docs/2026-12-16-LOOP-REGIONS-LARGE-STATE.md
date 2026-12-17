# Loop regions copying a large persistent state: a report from pcb-planner

16 December 2026. A report, not a fix. Found while profiling the PCB
router in `hyperswine/pcb-planner` (private) on fpr 0.22.0, Apple M-series,
macOS. The planner's own write-up is its
`docs/2026-12-15-router-performance.md`.

## What was seen

The router lays one connection at a time. Its state (`Routing`) is an
ordinary persistent record: an occupancy map (`std/map`, about 225,000 Int
keys holding `List String`), a map of laid track pieces by square, the
traces and vias so far. A failed attempt restarts from the state before
it, so the state is shared, not linear.

The router's search had already been rewritten to keep its own queue and
tables in linear values (`Vector 1`, `Map 1`), which took the `fpgalora`
draft from 21.0 s to 12.2 s. After that, about two thirds of the main
thread's samples were in the runtime, not in the program:

| Frame (main thread, `sample`, 10 s) | Samples |
| --- | --- |
| `foldGo` -> `fpr_applyN` -> `region_close` -> `kp_dup` (recursive) | 2,079 |
| `foldGo` -> `fpr_applyN` -> `region_close` -> `vec_release_in` (recursive) | 1,130 |
| the router's own search (`siftDown`, `push2`, `blockedIn`, map reads) | about 1,000 |
| `occupyTrace` loops -> `g_region_cycle` / `region_close` -> `kp_reaches`, `transfer_copy_in`, `dc_size_in` | about 100 |

(The stacks above `foldGo` were unwound as `???`, so which fold it is was
not seen directly.)

## Builds with regions off

Each built in its own cache (`XDG_CACHE_HOME`): the build cache does not
key on these variables, and a shared cache gave misleading numbers.

| `fpgalora` draft | Time | Peak footprint | Max resident |
| --- | --- | --- | --- |
| as built | 12.2 s | 11.2 GB | 4.3 GB |
| `FPR_NO_LOOP_REGIONS=1` | 4.9 s | 2.8 GB | 2.8 GB |
| `FPR_NO_CALL_REGIONS=1` | 21.3 s | 16.8 GB | 4.9 GB |

The routes are identical in all three. Before the search rewrite the same
held: 21.0 s as built, 12.2 s with both kinds off.

So loop regions cost this program 60% of its time and three quarters of
its peak memory, and call regions earn their keep.

## Where the loop regions are

`FPR_RECEIVE_NOTES=1 fpr compile --system=posix src/main.fpr out.s` lists
about thirty loop regions in the router, nearly all marked
"persistent copy-out for X (copy work depends on live state)". Among them:

- `$typed.mono.occupyTrace.1`, `.3`, `occupyDisc.1`, `occupyBox.1`: folds
  whose state is the whole occupancy map, each step inserting a few keys;
- `$typed.mono.addWires.3`, `.5`: the same for the map of track pieces;
- `$typed.mono.layeredWithHist.3`, `.5`, `$typed.mono.route.1`, `.10`,
  `ripNegotiate.1`: folds whose state is the whole `Routing` record.

## What it most likely is (not proved)

Each of these loops carries a large live state and allocates a little per
step (path-copied map nodes, a few list cells). Read from
`runtime/regions.inc`: a loop region defers its cycle until it has
allocated `FPR_REGION_GROWTH` (2) times the last copy's live bytes and at
least `FPR_REGION_FLOOR` (1 MB), then copies the live state. A state of tens
of megabytes is therefore copied whole every time the loop has made about
twice that in garbage. And on exit, `region_close` sizes (`kp_reaches`) and
copies (`kp_dup`) what the result still holds in the region. The program
enters such loops hundreds of times (once per connection and per trace
segment), each with the same big state, so the copying grows with
connections times state size.

Not checked: how much of the copy is of objects that were already outside
the region (an old map's untouched subtrees), and whether adoption ever
fires here.

## Ways on (for a decision)

1. **Decline a loop region whose live state is large against what a step
   allocates.** The compiler knows the state's type, not its size; the
   runtime knows both after the first cycle. A region that has copied a
   state of S bytes to free less than S could stop copying for that loop
   (a per-site retry back-off, as `retry_at` does within one run of the loop).
2. **Copy only what is in the region.** If `kp_dup` stops at objects
   outside the arena, a persistent map with a few new nodes costs a few
   nodes per copy. Worth checking against the profile first: the recursion
   depths (about 30) suggest whole structures are being walked.
3. **A per-function or per-project opt-out**, for a program that knows its
   loop state is big and long-lived. Today `FPR_NO_LOOP_REGIONS` is
   whole-program and `fpr.toml` cannot set it.
4. **Leave it to programs**: make the state linear (`Map 1`, `Vector 1`) so it
   is never copied. That works for pcb-planner's search, but its occupancy
   is shared by design.

Item 1 or 2 would help every program shaped like this one (a fold over a
large persistent map); item 3 is the quickest relief.

## How to reproduce

In a checkout of `pcb-planner` at a0f92f4 or later:

```sh
export PATH=$HOME/.fpr/0.22.0/bin:$PATH
for v in A=1 FPR_NO_LOOP_REGIONS=1; do
  C=$(mktemp -d); env XDG_CACHE_HOME=$C $v fpr build
  /usr/bin/time -l ./build/pcb-planner fpgalora /tmp/out --draft
done
```

The draft prints `draft: 1 connections not routed, 118 vias` in both
builds, and `fpgalora_draft.txt` is the same file.

## Current main follow-up, 17 December 2026

On Apple M4, macOS arm64, FP-RISC `be294289` (0.24.0-dev) with the
same planner revision `a0f92f4`, the penalty persists. Each build got
its own source snapshot, binary and empty cache. The explicit source
entry bypasses the planner's 0.22.0 project pin. The timed command is
only the route, with a fresh output directory for each invocation.

| Variant | Elapsed seconds in run order | Median seconds | Median peak footprint GB | Median max RSS GB |
| --- | --- | ---: | ---: | ---: |
| A default | 11.52, 11.29, 11.17 | 11.29 | 11.160 | 9.040 |
| B disable loop regions | 4.74, 4.31, 4.34 | 4.34 | 2.767 | 2.769 |
| C disable call regions | 13.05, 12.71, 12.40 | 12.71 | 16.803 | 9.226 |

GB is decimal. Footprint and RSS are separate `/usr/bin/time -l` readings.
B was 2.60 times as fast and used 75% less peak footprint. C made both
measures worse. All nine drafts retained the same unrouted UART_TX
connection and 118 vias. SHA-256 digests were identical across runs.

- TXT `02e52977c73d2d031ce6e6248e5ab07c2c2d566fa938459fdd8db4eba5771f9c`
- SVG `a9da05e4fd9e964ac7467bbd465958feca56f92da36f5ca1098c18e0c4b892cc`

Run from a directory containing both repositories with a built main compiler.

```sh
set -eu
export FPR_HOME="$PWD/fprisc"
unset FPR_NO_LOOP_REGIONS FPR_NO_CALL_REGIONS
d=$(mktemp -d)
for v in A B C; do
  mkdir -p "$d/$v/build"
  git -C pcb-planner archive a0f92f4 src fpr.toml footprints symbols | tar -xf - -C "$d/$v"
  (
    cd "$d/$v"
    export XDG_CACHE_HOME="$PWD/cache"
    case "$v" in
      B) export FPR_NO_LOOP_REGIONS=1 ;;
      C) export FPR_NO_CALL_REGIONS=1 ;;
    esac
    "$FPR_HOME/fpr" build src/main.fpr -o build/pcb-planner
  )
done
i=0
for v in A B C C B A B A C; do
  i=$((i+1))
  (
    cd "$d/$v"
    mkdir "out$i"
    /usr/bin/time -l ./build/pcb-planner fpgalora "out$i" --draft
    shasum -a 256 "out$i"/fpgalora_draft.*
  )
done
```

A separate default profile (`sample "$pid" 6 2`) placed 1,762 of 2,172
main-thread samples under `region_close` and 23 under `g_region_cycle`.
Of 1,581 under `foldGo → fpr_applyN → region_close`, 1,015 were under
`kp_dup` and 561 under `vec_release_in`. These are sample counts from
part of one run. They point to exit copying and cleanup as the first
place to investigate. The fold's exact source location is unconfirmed.

### What gets copied at close

In separate untimed builds with `--harts 1` and fresh caches, a temporary
counter summed the size argument to each direct `fpr_alloc` in `keep_spine`
and `kp_dup` in `runtime/xfer.inc`. Take the counter difference around
`kp_dup(r)` in `region_close` in `runtime/regions.inc`, classifying by
`sc->seq` (zero for call regions) and whether `sc->held` was set on entry.
These counts are cumulative allocation requests. They exclude allocator
overhead and raw vector buffers. They cannot measure unique live bytes.

| Build and scope | Closes | Adopted | Requested bytes in copies |
| --- | ---: | ---: | ---: |
| A call | 548 | 239 | 17,018,584 |
| A loop without held state | 2,374 | 1,802 | 7,629,109,496 |
| A loop with held state | 37 | 36 | 1,368 |
| B call | 373 | 130 | 1,491,952 |
| B loop | 0 | 0 | 0 |

Both instrumented outputs match the hashes above. The largest single
A loop copy requested 33,242,976 bytes. The 572 non-adopted loop exits
without held state account for nearly all measured copy traffic. Changing
only how often a loop cycles may therefore miss the dominant cost.

For this draft, use B as a local build experiment. Keep compiler defaults
unchanged. Next, identify the high-copy folds by source location and
test skipping region placement for those folds only. Compare against
A and B on both this draft and a long-running bounded-memory loop.
Require matching outputs and check peak memory on both before widening
the change. No runtime instrumentation ships with this report.

## Selective host loop closure, 17 December 2026

The implementation on top of `be294289` applies the existing loop reset
ownership rule at exit. While a pure loop runs, an enclosing pool outlives
it. An immutable node owned by that pool can be returned directly, including
an older list tail reached halfway through a spine. A stack-local plan
carries the closing arena through sizing, copying and vector cleanup. All
three walks stop at the same retained nodes. Counting outer nodes as new
storage would incorrectly favour adopting an entire mostly-dead arena.

The plan disables pruning for consuming twins marked as mutating, receive
loops, pending calls, fixed heaps and scopes with newly received messages.
Vectors still use their move, map or copy logic. An ownerless transfer
slab is never evidence of a longer lifetime. Explicit keeps and builtin
heap operations retain their existing deep-copy semantics. No changes
to loop placement, cycle thresholds or the adoption threshold.

### Measuring copies

Set `FPR_REGION_PROFILE=1` **when building** with the updated compiler.
This selects a separate runtime cache entry. The native host prints totals
to stderr on normal exit. For example, in the planner snapshot above:

```sh
FPR_REGION_PROFILE=1 XDG_CACHE_HOME="$(mktemp -d)" \
  fpr build --harts 1 src/main.fpr -o build/profile
mkdir -p measured
./build/profile fpgalora measured --draft
```

- `closes` counts exits with an open region.
- `adopted` counts exits that transferred whole slabs.
- `selective` counts exits eligible to prune outer cells, including adoptions.
- `managed_copy_bytes` sums managed allocation requests during close,
  including repeated copies. As in the original probe, it excludes raw
  buffers, allocator overhead, cycling and adopted storage.

For timings, use an ordinary build without profiling. The test in
`tests/sol-checks/region-close.sol` builds both ways against the same cache.
Its native fixture checks nested ownership, list tails, sizing, a mutation
into a young slab, a receive region, a boxed vector and a cycled state.

### PCB Planner results on the same Mac

Same snapshot, outputs and `/usr/bin/time -l` protocol as above. Reused
the three original binaries for controls A, B and C. D uses the rebuilt
0.24.0-dev compiler and updated host runtime with ordinary defaults in a
fresh cache. Run order A D B C C B D A B A C D. All 12 text and SVG pairs
match the hashes above, including the same unrouted UART_TX and 118 vias.

| Variant | Elapsed seconds | Median seconds | Median peak footprint GB | Median max RSS GB |
| --- | --- | ---: | ---: | ---: |
| A original default | 13.26, 12.35, 11.65 | 12.35 | 11.160 | 6.906 |
| B original without loop regions | 5.78, 4.66, 4.53 | 4.66 | 2.767 | 2.769 |
| C original without call regions | 14.10, 13.69, 13.53 | 13.69 | 16.803 | 7.650 |
| D selective closure | 5.76, 4.93, 5.07 | 5.07 | 1.692 | 1.694 |

D is 2.44 times as fast as A at the median with 85% less peak memory.
The 5 s target was missed by 70 ms in this comparison. D is 0.41 s
slower than B and uses 39% less peak memory. The 3.5 GB footprint,
500 MB managed copy and byte-identical output targets all passed.

A separate D profiling build with one hart produced the same files.
Across 2,411 loop exits, managed copy requests fell from 7,629,110,864
bytes to 76,086,216 bytes (99.0% less). Adoptions fell from 1,838 to 479.
Outer nodes no longer count toward the adoption threshold, so fewer
entire slabs of temporary allocations follow the result. Call regions
accounted for another 16,942,056 bytes across 563 exits, with 241 adoptions.

A second comparison alternated D and B in pairs (D B, B D, D B, B D,
D B). D took 4.99, 5.03, 4.73, 5.02 and 4.90 s (median 4.99).
B took 4.93, 5.25, 4.52, 5.23 and 5.52 s (median 5.23). All ten more
output pairs matched. The ordering by speed reversed, so there is no
clear speed winner between B and D here. Four of eight D runs finished
within 5 seconds. D consistently used less memory.

In a separate three-second sample at 2 ms intervals, 45 of 1,113 main
thread samples contained `region_close` (4%, previously 81% in a longer
sample). Different sampling windows limit the comparison. Profile the
planner's map lookups and priority queue next before changing placement.

### Local validation

The original runtime failed the nested boundary assertion. The new
fixture passed under macOS arm64 and x86-64 (Rosetta), both compact and
legacy cells, with eight loop closures and six eligible for pruning.
The compiler-generated test carries a string and list through 10,000
and 1,000,000 steps, requiring caller growth under 1 MiB. The host
standard-library suite passed 70/70, including typed actor messages.
The explicit million-turn loop, vector shape and fixed-heap admission
tests also passed. For admission, the test build defined
`FPR_ADMISSION_TEST` in the actor runtime and used the probe updated
to `V_UNIT` (306 refusals, rollback and cancellation checks passed).
The builtin runtime received a syntax check only. No hardware or
hosted CI run was part of this measurement.

## Stages 4–6 on top of 29d758c9, 17 December 2026

### 4. Adaptive first opening

The 64-bit POSIX runtime can now delay the first opening of a compiler
loop by **one allocation checkpoint**. A short execution trains its site
when it transfers the entire arena to the parent, reclaims nothing, and
allocated at most one slab there. A second trip or a copy clears this
evidence. After enough consecutive adoptions, the next execution leaves
its first checkpoint in the caller. The observation is consumed, so the
next checkpoint opens normally even if the actor migrates. This does
not change an existing region's reset schedule. Allocation may overshoot
a checkpoint by a whole iteration.

The compiler passes a 10-bit nonzero site bucket and two threshold bits
in the previously unused argument of `$regionSeq`. Older zero arguments
remain valid. A bounded table of 4,096 atomic tickets ties a hint to a
sequence number. Overwriting a ticket loses the hint. The 1,023 site
buckets are approximate. Names that hash together can influence the
timing of a delay, never lifetime checks or how many checkpoints an
invocation may skip. No tickets are issued for sequences beyond 52 bits.
Explicit arenas, pending calls, receive entries and builtin heaps keep
their previous opening rules. Fixed heaps and mutating trips cannot use
a delay.

### 5. Sharing at closure

Pure selective closures use a 32-slot, direct-mapped index on the stack.
A sizing visit records the source address with no destination. Only a
matching address with a copied destination can satisfy a later reference.
The copier checks list tails as well as fields. Entries live for one
close. Collisions can cause another copy, so there is no guarantee of
preserving every alias. The table costs 512 bytes on a 64-bit host.
Nothing relies on structural equality. Vectors and actors retain their
own handling. Cleanup only walks the result if a vector was actually
copied. Ordinary keeps, messages and mutable closures do not memoize.

### 6. Late SSA analysis

After the existing allocation-free loop check, the simplifier counts
constructor words, opaque call sites and writes in surviving cyclic
blocks, using reachable blocks if there is no local cycle. These counts
describe static sites. They do not predict exact bytes or iteration
counts. The initial policy is deliberately simple.

| SSA evidence in the loop | Short adoptions required |
| --- | ---: |
| Writes or constructor reuse | No delay |
| Calls with unknown allocation | 3 |
| Direct constructors without those calls | 1 |
| Other surviving checks | 2 |

The compiler only annotates a direct sequence argument flowing into a
known local loop. The verifier checks the edited SSA and code generation
revision 317 invalidates old cached output. Inspect the analysis and
feedback from a checkout with a rebuilt compiler.

```sh
FPR_TYPED_IR=regions ./fpr compile --system=posix tests/base/regionfeedback.fpr /tmp/feedback.s
FPR_REGION_PROFILE=1 ./fpr build tests/base/regionfeedback.fpr -o /tmp/feedback
/tmp/feedback
./fpr sol tests/sol-checks/region-close.sol
```

### Measurements

On the same M4 and planner snapshot, five paired drafts used the previous
default (A) and stages 4–6 (B), with separate build caches and no profiling.
Run order was AB BA AB BA AB. Each text and SVG file matched the original
SHA-256 digests, including the existing unrouted connection.

| Build | Seconds | Median | Median peak footprint |
| --- | --- | ---: | ---: |
| A | 4.46, 4.52, 4.52, 4.51, 4.57 | 4.52 s | 1.692 GB |
| B | 4.78, 4.49, 4.52, 4.47, 4.49 | 4.49 s | 1.694 GB |

These differences are too small to establish a performance win. The
one-hart profile recorded 82 delayed openings. Loop closes fell from
2,411 to 2,329 and adoptions from 479 to 397. No repeated copies hit the
index here. Managed loop copy requests held at 76,086,216 bytes.

Two targeted workloads exercise the mechanisms separately.

- The compiler-generated `grow` loop in `regionfeedback.fpr` delayed 25
  openings over 100 invocations on both macOS arm64 and x86-64 under
  Rosetta. The result was 100, also with loop regions disabled.
- A separate native probe returned 16 references to one 4 KiB string
  from each of 100 loops with 10,240 discarded cons cells per iteration
  to force copying. Checking every byte gave 1,400 shared hits and
  862,400 managed bytes versus 6,630,400 before (87% less). The amount
  saved depends on index collisions. The permanent regression also
  checks a node shared between a list head and tail by pointer identity.

The direct hook tests checked a second site's independence, a forced
opening on the next checkpoint and a retry on the following invocation.
The nested, mutating, vector, transfer-slab and million-step cases passed
with compact and legacy cells on arm64 and x86-64 under Rosetta.
The OptRegression and LoopOptimize suites passed, including the cost
checks for exit-only allocations and writes. All 70 standard-library
goldens and the four-hart fixed-heap admission test passed (306 forced
refusals). Builtin C received a syntax check only. These are local
checks, without hosted CI or physical board runs.
