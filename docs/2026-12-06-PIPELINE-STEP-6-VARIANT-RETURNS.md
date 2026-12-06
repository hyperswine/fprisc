# Pipeline consolidation, Step 6, slice 6c: variant returns on typed Core

6 December 2026. Branch `pipeline-consolidation`. Third slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6b](2026-12-06-PIPELINE-STEP-6-LOCAL-UPDATES.md).

## Result

- A function that answers a small sum (an `Option`, a `Result`, a
  three-way answer) on every path answers its discriminant and fields in
  registers. This is now made on checked code, as the link stage "checked
  variant returns" (`Core.Typed.VariantReturns`), the last stage, after
  reuse.
- The erased pass that did it (`Core.Opt.VariantReturns`, 204 lines) is
  deleted. `Core.Opt.PairReturns` keeps only product returns.
- Only the typed lowering reads a twin's words. A twin, and every function
  that calls one, is emitted from its typed lowering; a missing one is a
  compile error naming it. The erased optimizer sees them only as imports.
- Functions still lowered from erased Core, posix: those kept because the
  erased optimizer made them call a `$worker.` 1,129 -> 572, and those with
  no typed lowering at all (mostly the erased twins themselves) 2,162 ->
  1,033. QOS: unchanged at 9 and 15.
- `FPR_NO_PAIR_RETURNS=1` and `FPR_NO_TYPED_LOWER=1` each turn the stage
  off. The second is now also an option (`cgTypedLower`), so it reaches the
  link stages and the build cache key (`-notypedlower`).
- posix: 0 failures; allocation sites 90,101 -> 89,550; emitted assembly
  17,581,155 -> 17,507,465 lines.
- QOS: the stage does not run (QosApp has no product returns). All 161
  programs are byte-identical to the slice's base, with the build hash in
  unit names taken out.
- Benchmarks: the same output and the same peak memory.

## What a variant twin is

`f` answers a sum `T` when every leaf of its body (the arms of its `if`s,
`case`s and lets) either builds a constructor of `T`, or is a call to a
function that answers `T` the same way. A trap is also allowed. Its twin,
`$worker.retW.$variant.f`, answers `W` words instead of a cell:

- word 0 is the discriminant: a `Bool` for a sum of two constructors
  (`False` for the first), otherwise the variant number;
- the next words are the constructor's fields, then `0` up to `W`.

`W` is one more than the widest constructor's arity, at most the product
width of the target (8 on 64-bit hosted targets). A sum travels as words
only when:

- its type is not linear;
- every field, with the type's arguments put in, is one word: `Int`,
  `Bool`, `Unit`, `String` or a type variable;
- it has at least two constructors and one of them has fields.

So `Option Int`, `Result String Int` and `Three = One | Two Int | Many Int
Int` travel as words. `Option (List Int)` does not.

Admission works over each cycle of the call graph at once: a function that
only forwards to other members (`seek` calling `pick` or itself) is admitted
when some member builds the sum. A loop that the region plan gives a loop
region is left out before admission, and so is every function that forwards
to it. Its twin would only duplicate the loop, and the plan keeps its
parameters and result calls.

## Sites

A call is redirected to the twin only where its answer is taken apart at
once:

- `let t = f x in ...` where `t` is read only as the scrutinee of `case`
  arms whose patterns are constructors or `_`. Aliases of `t` count as `t`.
  `t` must not be captured by a closure, passed to a call or a join point,
  or written over by reuse.
- `case f x of ...` with constructor or wildcard patterns.

The call may sit under a call region (`CallRegion`), as the region planner
leaves it. The twin of a function that forwards calls the callee's twin,
its own included, once all twins exist (a second pass over the image, as
for product returns).

## The typed lowering

`LowerTyped.plan` handles both sides on the plan, before normalization:

- In a twin, each leaf becomes a packet: a constructor (built, nullary,
  reused or applied) becomes `$pack.W discriminant fields padding`; a
  forward to a twin of the same width is returned as it is; a region exit
  copies the exit's words out of the region (the same copy the erased
  `regionResult` made).
- At a site, the let binds the packet, and each test of `t`'s constructor
  and each read of a field becomes a test of word 0 and a read of a word.
  The possible constructors narrow as tests are decided, as the erased
  reader did.

Anything else is refused: a result of a twin that is not of its sum, or a
site whose local is read without a test of its constructor.

## Why the twins are forced onto the typed lowering

The erased lowering of a twin still builds its constructors, and the erased
lowering of a site still reads a cell: neither agrees with the other side's
typed code. The slice's first corpus run showed that the erased optimizer
also copied them: `PairReturns` made product twins (`$worker.ret2.admit`, `...stepI`, `altGo`)
of functions whose bodies call a variant twin, and those copies had no
typed lowering. So:

- `Codegen.nativeSelect` makes every twin, and every function whose body
  names one, authoritative, and stops the compile if one has no typed
  lowering.
- `emitTypedProductProgramWithImports` hands those functions to the erased
  optimizer as imports and puts them back unchanged.
- The `# typed lowering:` report counts them as `variant=`, not `direct=`.
  Even `FPR_TYPED_LOWER_CHECK=1` cannot compare them: their erased lowering
  stands for different code. `typed-lowering-agreement` still requires
  `direct=0` in check mode and the same assembly in both modes.
  `decline-census` lists the new field: 108 over its corpus.

The cost is that these functions miss the erased passes that only exist on
erased Core (`LocalPacks`, the erased product sites, vector kernel sites).
That was not counted per function. The benchmarks show no change in output
or peak memory.

## Sites after entry ticks

Inlining and tick batching can put entry ticks before a call:
`let t = (tick; hexVal c) in case t of ...`. A site looks through those
ticks, and the twin call stays after them. Without this, `hexGo` in
`std/json` (a loop with a planned region) read a `Some d` cell for every
hex digit where the erased pass had called the twin. The plan's reader
already looked through the erased form of a tick (a prefix let).

## What differs

Against slice 6b (`ba650eea`), same corpus lists.

| program | allocation sites |
|---|---|
| `tests/std/hashmap.fpr` | 747 -> 533 |
| `examples/inventory.fpr` | 7,158 -> 7,062 |
| `examples/printer-host.fpr` | 8,394 -> 8,311 |
| `examples/printer-telemetry.fpr` | 1,485 -> 1,431 |
| `tests/std/mqttpump.fpr` | 780 -> 726 |

29 programs have fewer sites, and 8 have 3 or 6 more (`store`,
`storeconc`, `storewire`, `apps`, `codec`, `service` twice, `swarm`). In
those 8 the allocations themselves did not change. The backend shares one
bump-refill call between allocations that get the same register and size
(`planBumpRefills`), once there are enough of them. When a function calls a
twin, its registers change, a pool falls below the threshold, and each of
its allocations calls `fpr_alloc` itself. `infer` in `std/decode`, for
example, no longer allocates a `Result` cell (it calls the `toInt` twin),
but now has 4 `fpr_alloc` calls where it had 1.

The benchmarks gave the same output and the same peak memory.
`apps/csv_hashmap` and `apps/wordfreq_hashmap` are 34 KB smaller, and the
rest are unchanged. Times were within noise. They were measured while a
corpus ran: binaries identical to the base varied by up to 27%.

## Verification

- `make unit-tests`: all 58 suites pass.
  - The new suite `TypedVariantReturns` covers which sums travel as words,
    admission (a loop through an admitted function, a planned loop region, a
    value passed in, an unknown callee), sites (a let, a case over a call, a
    value kept whole, a pattern that binds the value, a call under a region,
    a call after entry ticks), twins, and redirection, including a forward
    through a region exit.
  - `LowerTyped` adds four plan checks: a twin packs; a site reads word 0
    and word 1; a value read whole is refused; an unread local is kept.
  - `CorePipeline` loses the erased variant checks.
- Sol checks (`tests/run.sol --jobs 5`): 50 run. std golden: 64 cases, 0
  failed. One check failed: `typed-lowering-agreement`. In check mode
  (`FPR_TYPED_LOWER_CHECK=1`) it saw functions emitted without a
  comparison, which were the variant functions. They now have their own
  report field (see above). That change touches only the report. After it,
  `typed-lowering-agreement` passes and `decline-census` reads the new
  field. The other 48 checks were not rerun.
- `FPR_NO_TYPED_LOWER=1` compiles with no variant twins (checked on
  `compact` and `game`).

## What Step 6 still has to do

Of what is still lowered from erased Core on posix, most are product twins
made by the erased `PairReturns` (`$worker.ret2.*`, `$worker.ret3.*`) for
loops with a planned region. The largest group is `std/map`'s `insGo`,
`remGo`, `altGo` and `buildAsc`. The rest of Step 6, in order:

1. Product returns of loops with planned regions, then nested returns and
   stored lists. After that, `Core.Opt.PairReturns` can go.
2. `LocalPacks` and the reuse pass's list spines and owned maps
   (`$worker.mapown`, `$worker.maplookup`).
3. The 19 functions changed by a late erased pass (`optimized`).
4. ARC in `LowerTyped`, then the deletions: `Codegen/Lower.hs`,
   `Core/Opt/Pipeline.hs`, the plan-against-erased comparison, and
   `Core.Typed.Erase` if nothing else needs it.

Two smaller items owed:

- `ProductParameters` still computes variant results (`variantResults`,
  `withImportedVariantResults`, `withCloneVariantResults`). Only the cache
  key, `Mono` and tests read them now.
- A bump-refill pool could be planned per size alone, not per destination
  register, so that a register change does not dissolve it.
