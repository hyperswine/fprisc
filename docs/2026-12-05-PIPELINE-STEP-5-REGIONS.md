# Pipeline consolidation, Step 5, slice 3.1: region placement in the link pipeline

5 December 2026. Branch `pipeline-consolidation`. First part of the third
slice (reuse and regions) of Step 5 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 2](2026-12-05-PIPELINE-STEP-5-PRODUCT-RETURNS.md).

## Result

- Where the regions go is decided in the link pipeline, as the stage
  "checked regions", after field workers and before product returns. It was
  decided at emission, after every typed stage.
- The call regions of the plan are written into the checked code at that
  stage (`CallRegion` nodes in closed typed Core). The stages after it see
  them.
- The regions of loops and receive loops are not written into the code. The
  plan names their functions; at emission it is settled on the program the
  later stages made, and the helpers are built from that program's typed
  functions as before.
- Product returns no longer needs its two region fallbacks: `regionCall` is
  removed, and so is the planner's allowance for a twin's plain name.
- Output: the posix corpus is 0.02% smaller, with five dead twins gone. The
  QOS corpus is byte-for-byte the same size and census. Benchmarks are
  unchanged in time, peak memory and output.
- **Not done in this part:** the planner still reads an erased projection of
  the program, and the loop twins stay on the erased pass. See "What is left".

## Why the order had to change

Slices 1 and 2 put field workers and product returns on typed Core as link
stages. Region placement ran after them, at emission, on an erased
projection, and its result was an erased program plus a typed region
program, not closed typed Core. Two things followed.

1. Product returns ran blind to regions. A call it had sent to a twin could
   later be put under a call region, whose exit hands one value out. Two
   fallbacks covered it: erasure and lowering turned a twin call under a
   region back into the function (`regionCall`), and the planner accepted the
   plain name of a twin as a known global.
2. No typed stage could run after placement. Reuse must: a region exit
   resets a pool, and no reused cell may span it. So reuse could not move to
   typed Core while placement stayed at emission.

## The stage

`Compiler.Compile.Link`, "checked regions", on the targets that have
regions (not `--builtin`, not `--arc`, `FPR_NO_RECEIVE_TURNS` unset).

1. **Plan** (`Compiler.Native.Regions.planPrograms`). The planner
   (`ReceiveTurns.receiveTurns`) runs over every artifact of the image at
   once, exactly as it did at emission, and stops before any program is
   built. A `Plan` holds the groups (members, boundaries, live and invariant
   parameters), the helpers each group will get, and for each function the
   callees whose calls take a call region.
2. **Call regions** (`Core.Typed.Pipeline.callRegionsProgram`, through
   `Linked.callRegionsLinked`). Each function outside the planned groups has
   the planned calls wrapped in `CallRegion`, with the same walk the typed
   region builder used (`Core.Region.Flow.wrapCalls`). The changed
   definitions are verified and re-erased like any link stage's.
3. **Later stages** run on that code. Today that is product returns.
4. **Settle** (`Regions.settle`, at emission). `ReceiveTurns.rebase` carries
   the plan to the final program and checks that its groups still hold there
   (`validateSource`: no member lost, no dead parameter made live, no
   invariant argument changed, no cycle that passes no boundary).
   `Regions.Typed.rebuild` then builds the loop helpers from the final typed
   functions. Functions outside the groups are `Original`: their call
   regions are already in their code. The members of a group take their call
   regions here, as before, since their bodies are copied into the helpers
   without them.

What a later stage must keep: the functions of a planned group, their
parameters, and their calls in result position. `validateSource` refuses a
program that broke this; it is a compile error, not a silent loss of a
region.

## Product returns after the change

- A pattern binding of a call under a region is not a site: the bound
  expression is the region, not the call. Before, the site went to the twin,
  the region then wrapped it, and `regionCall` sent it back to the function.
  The twin was made and, where that was its only site, never called. Five
  such twins are gone from the posix corpus (`splitSlash` in
  `examples/inventory.fpr` was checked by hand: its one site is under a call
  region).
- A result that is a call under a region still says which product the value
  is (`Leaf` `Call`), so the function is admitted as before. Its twin keeps
  the call as it is and reads the fields from the value
  (`Codegen.Lower.unpackProduct`).
- The loop exclusion stays. It covers every planned group: a group's
  members call each other in result position only.

## What differs

| | posix (151) | QOS (161) |
|---|---|---|
| compile failures | 0 | 0 |
| emitted assembly lines | 17,592,299 -> 17,589,346 (0.9998) | 23,329,690 -> 23,329,690 |
| distinct plain product twins | 150 -> 145 | none (no product returns on QOS) |
| functions emitted directly from the typed plan | 91,798 -> 91,790 | 135,463 -> 135,463 |
| functions in the `worker` emission class | 1,146 -> 1,148 | 13 -> 13 |
| functions lowered from the typed region program | 22,059 -> 12,546 | 29,944 -> 12,455 |

The last row is the functions with call regions and no loop: they were
`Ordinary` bodies of the region program and are now plain checked functions.
The QOS columns show the move alone, without product returns: nothing in the
output changed.

## Measured

Benchmarks, best of five, slice 2 against this slice (M4, same session):

| Program | slice 2 | this slice | ratio | peak MiB |
|---|---|---|---|---|
| apps/format | 0.158 s | 0.157 s | 0.995 | 394.5 = 394.5 |
| apps/records | 0.208 s | 0.208 s | 0.998 | 127.1 = 127.1 |
| apps/sim | 0.174 s | 0.174 s | 0.998 | 4.6 = 4.6 |
| apps/treemap | 0.293 s | 0.298 s | 1.016 | 45.9 = 45.9 |
| apps/treemap_mutmap | 0.139 s | 0.137 s | 0.986 | 118.0 = 118.0 |
| clbg/binarytrees 18 | 0.371 s | 0.371 s | 0.999 | 88.6 = 88.6 |
| clbg/fannkuchredux 10 | 0.364 s | 0.362 s | 0.995 | 5.1 = 5.1 |
| clbg/nbody 5000000 | 0.495 s | 0.506 s | 1.021 | 3.2 = 3.2 |
| clbg/spectralnorm 2000 | 0.606 s | 0.608 s | 1.004 | 3.2 = 3.2 |
| clbg/mandelbrot 4000 | 1.112 s | 1.108 s | 0.996 | 7.4 = 7.4 |
| clbg/fasta 2500000 | 0.452 s | 0.454 s | 1.004 | 5.6 = 5.6 |
| sha | 0.045 s | 0.044 s | 0.993 | 39.2 = 39.2 |
| strbuild | 0.036 s | 0.036 s | 1.003 | 122.2 = 122.2 |
| helpers | 0.072 s | 0.072 s | 1.001 | 3.0 = 3.0 |

Outputs are identical on every row.

Compile cost, slice 2 compiler against this one, bytes allocated by the
compiler (`+RTS -s`, fresh unit caches): `examples/logbook.fpr`
52,832,498,712 -> 53,186,934,560 (+0.67%), `examples/pos1.fpr`
71,907,170,408 -> 72,376,239,512 (+0.65%). The extra work is the second
preparation of each artifact's region input and the re-verification of the
definitions that take a call region. Wall-clock times were taken on a loaded
machine and are not reported: three interleaved runs gave +3% to +4.5%, a
fourth gave the new compiler faster.

## The gate

The stand-in for the retired QOS `check-all`, accepted for the remaining
Step 5 slices, from QOS `0121251` with this tree as `FPRISC_ROOT`:

- `fpr sol tools/sweep.sol`: Sol build, package and run smoke passed.
- `fpr sol tools/native-fixtures.sol plic blockrange`: 2 passed.
- `fpr sol tools/native-image-check.sol rv64`: 3 passed.
- All 161 programs of the QOS corpus compile for `qa64` (0 failures).

The pair for this slice is this commit + qos `0121251`.

## Verification

- `make unit-tests`: 55 suites pass. `RegionInterfaces` has two new checks
  (a plan's call regions go into the checked code and the plan settles on
  it; a planned loop settles into the same helpers as direct placement).
  `TypedProductReturns` checks the three region rules above.
- Sol checks (`tests/run.sol --jobs 6`): 50 run, 0 unexpected outcomes,
  conformance and std golden among them.
- Posix corpus 151 and QOS corpus 161 compile, 0 failures.
- Benchmarks above: identical outputs and peak memory.

## What is left

- **The planner reads an erased projection.** Its cost equations
  (`Cost.costProgram`), its allocation and liveness analyses
  (`Core.Region.Analysis`) and its tail-structure test are over erased Core.
  Types, interfaces and copyability already come from the checked program.
  The stage therefore erases the program once to plan; only the definitions
  a later stage touches are erased again. Porting the cost analysis to typed
  Core is its own piece of work and is not needed by the next slices.
- **Loop and receive regions are a plan, not code, until emission.** Their
  helpers take control cells (the pool mark, the sequence number, the
  receive state) that are not source types, so they stay in the region
  program (`Core.Region.Syntax`). A typed stage after placement reads the
  plan to know which functions are loop members.
- **Every placed function has a checked owner.** Preparation requires a
  checked interface for each local definition. Call-region evidence comes
  from the caller's checked body. Emission verifies that the result contains
  exactly the checked definitions and the planned helpers, and rejects a
  missing owner or a helper name collision. Linked artifacts share a cost
  analysis of the merged definitions.
- **Only the checked emitter constructs region bodies.** The planner
  validates tail positions and records group membership, boundary roles,
  live state and eligible call targets. Publication checks the emitted
  declarations, parameters and free globals, and counts pending regions in
  the actual bodies. The counter regression has an independent expected
  expansion for its entry, inner loop and cold cycle helper.
- **Loop twins** stay on `Core.Opt.PairReturns`, with the rest of the
  slice 2 remainder.
- Next: constructor reuse on typed Core as a link stage after "checked
  regions" (3.2), then spine, element and owned-map reuse and Step 3b (3.3).
