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
