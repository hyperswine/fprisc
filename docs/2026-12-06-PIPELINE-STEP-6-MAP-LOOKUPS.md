# Pipeline consolidation, Step 6, slice 6l: std/map lookups by a known comparator on typed Core

6 December 2026. Branch `pipeline-consolidation`. Twelfth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6k](2026-12-06-PIPELINE-STEP-6-CLAUSE-SITES.md).

## Result

- `std/map`'s walkers `getGo`, `getOrGo` and `memberGo` take the map's
  comparator as a parameter and call it at every node they pass, through the
  generic apply. The erased reuse pass (`Reuse.ListSpine`, "lookup twins")
  copied a walker with the comparator inlined, as `$worker.maplookup.NAME`,
  behind a run-time test of the map's comparator. Only a function lowered
  from erased Core called those twins: a function lowered from typed Core
  called the walker as written. With slice 6k, `tests/std/maplookup`, the
  program written for the twins, had no specialized lookup left, and
  `logbook`, `inventory`, `pos1`, `printers` and `printer-host` carried twins
  that nothing called (lowered from erased Core all the same).
- Now `Core.Typed.MapLookups` does it on typed Core, as a link stage after
  the first round of inlining. A saturated walker call whose comparator is a
  local `c`, with exactly one candidate `g` of `c`'s type, becomes

      if $fnIs c g then getGo g k t else getGo c k t

  `$fnIs` answers whether `c` is `g` itself: the same code, nothing
  captured. When it does, `c` and `g` are the same function, so the rewrite
  holds for every map, whatever the candidates are; a map built with another
  comparator takes the general walk. The candidates only decide where the
  test pays. The callback specialization that follows clones the walker with
  `g` for the calling function (`$typed.mono.CALLER.N`), and the second
  round of inlining inlines `g` into the clone: `Ord.string` becomes a call
  of `strCompare` whose answer is taken apart where it is made, `Ord.int` a
  compare of two registers.
- The candidates are the global comparators of the artifact (the unit) the
  call is in, in two ranks: first what `Map.strings` and `Map.ints` name and
  a global that `empty` is applied to; then a global that `fromList` or
  `fromDistinctAscList` is applied to, and a global in the comparator field
  of a `Map` built outside `std/map` (an `empty` inlined). A comparator is
  read through the locals that a `let`, a pattern or an inlined clause
  function's match binds to it. A site takes the first rank that has a
  candidate of its comparator's type, and only when that rank has one.
- On the 37 posix programs that change: `$fnIs` tests in the assembly
  76 -> 796, and calls of a generic walker with no test before them in their
  function 796 -> 109. Walker clones: 5,809 -> 6,161 `$typed.mono`
  functions.
- Not covered, the 109:
  - `std/map`'s own `member` where it stays a call (in 19 programs): the
    stage leaves `std/map`'s definitions as they are;
  - a call in a polymorphic function, whose comparator's type is a type
    variable: typed Core cannot say that the candidate's type is the
    variable's. `std/hashmap`'s `getOr` and `member`, and functions with no
    signature: `settled` in `std/live`, `add` in `std/poller`, and `store` in
    `examples/service`, the one program with more calls left without a
    test (1 -> 2);
  - the others are calls whose comparator is not a local with one candidate
    of its type in its unit: in `std/decode`, `std/store`, `std/json`,
    `std/live`'s `register`, the printer dashboard's modules and `wasmvm`,
    and 10 in `tests/std/hashmap`'s `main`;
  - builds without inlining or with ARC: the stage runs only with reuse on,
    as the erased pass did. `FPR_NO_MAP_LOOKUPS=1` switches it off.
- Deleted: the lookup twins of `Reuse.ListSpine` (`lookupTwins`,
  `walkerPlans` and their helpers) and their roots in the owned-map analysis
  (`Reuse.Analysis.lookupRoots`). The erased owned-map workers are the
  same: 34 walkers and 9 return twins of them on the posix corpus, before
  and after, in the same four programs.
- posix corpus:
  - functions lowered from erased Core: 165 -> 76;
  - functions kept because they call a worker an erased pass made: 79 -> 13;
  - return twins made by the erased `PairReturns`: 22 -> 16. The six that go
    are `namedAtoms` in `std/view`: it called a lookup twin, and it and its
    return twin are now made on typed Core;
  - allocation sites in the program text: 90,497 -> 90,782. Each walker clone
    holds the `Some` its walker builds; a lookup allocates what it allocated
    before;
  - assembly: 17,631,624 -> 17,696,861 lines (+0.37%). The callback
    specialization makes one walker clone per calling function, where the
    erased pass made one twin per unit.
- QOS corpus: functions lowered from erased Core 15 -> 0, kept for an erased
  worker 9 -> 0. Every function of the 161 programs is now lowered from typed
  Core.
- Compile cost. The stage, the walker clones and their test sites cost
  `examples/pos1` 750 MB of compiler allocation (75.26 GB with the stage
  switched off, 76.01 GB on), which took it past the `compile-budget`
  limit (10% over the recorded 68.98 GB, 75.88 GB). Of the 750 MB, 227 MB
  is the stage itself and the check of its link; the rest is the code it
  adds, compiled.
- The binder-identity check that the link and the typed verifiers make
  after every stage now marks the identities in a bit array
  (`Core.Identity.distinctBinderIds`) where it built a set of them, and the
  link finds an imported private contract in a map of the published ones
  where it scanned every symbol for each import. Same answers, and the
  same output on the corpora; `pos1` 75.58 GB (+9.6% over the baseline,
  0.37% over slice 6k's 75.31 GB). `hello` and `std-live` are unchanged
  (2.61 GB and 10.47 GB).
- codegenRev 285 -> 286.

## Verification

- `make unit-tests`: all 59 suites pass. `TypedMapLookups` is new, with 29
  checks:
  - the calls that get the test: `getGo` with a local comparator (the test
    names `$fnIs` and the candidate, the passing branch walks with the
    candidate and does not mention `c`, the other branch is the call as
    written), `getOrGo` (comparator second) and `memberGo`;
  - the calls left alone: a candidate of another type, a polymorphic
    comparator, two candidates of the type in the first rank that has one,
    an argument with work in it, a comparator already known, a partial call,
    another module's `getGo`, and no candidates;
  - the ranks: the second serves when the first has none, and the first wins;
  - the candidates: `Map.strings` names `Ord.string`; `empty` applied to a
    global is the first rank; `fromList` applied to a global and a `Map`
    built over a let-bound global are the second; a clause parameter is read
    through; a closure or a global value is no candidate; bindings are read
    per function;
  - `std/map` known by `insGo` and `balance`, and its own definitions and
    clones told apart;
  - a function that calls a walker of `std/map` says so, and one that calls
    another module's `getGo`, or no walker, does not (the stage rewrites only
    the functions that call one).
- posix corpus, at codegenRev 281 against slice 6k: 114 programs
  byte-identical, 37 changed, 0 failures. QOS corpus: 157 byte-identical,
  4 changed (`programs/liveboard`, `programs/pos1`, `tests/mvuweb`,
  `tests/pos`), 0 failures.
- The build committed (codegenRev 286, the switch, the identity check)
  against the codegenRev 281 build of those runs: all 151 posix and 161 QOS
  programs compile, their sizes, allocation sites, lowering reports and
  kept functions are the same, and their assembly is the same once the
  revision is read out of unit names and of the byte strings that hold a
  unit's key.
- The 22 changed `tests/std` programs with an `.expected`, built and run:
  output as expected (`store`, `storewire` and `durable` with the path
  arguments `std-golden` gives them). `examples/wasm/calc` (with no
  arguments, and with two expressions) and `wasmtest` (57 of 57 cases pass)
  print what they printed with slice 6k.
- `examples/pos1` driven end to end (`tests/bench/e2e`), with each build:
  every sale acknowledged and in the shop log. One cashier making 200 sales
  (403 frames each run): 32.54 to 32.65 billion instructions retired against
  32.69 to 32.78 billion with slice 6k, four runs each. Eight cashiers making
  25 sales each: the frames received vary between runs (465 to 579, from
  broadcasts) and the instructions follow them, 140 to 150 million a frame
  with either build.
- Benchmarks: 33 of the 34 that link have code sections identical to slice
  6k's. `tests/bench/apps/treemap` changes: its lookups go through a typed
  clone where an erased twin served; same output, 0.30 to 0.31 s and 46 MB
  peak with either build. `tests/bench/workers.fpr` does not link, as
  before. Built again with the committed build, every benchmark's code
  section is the same but for the revision constant it compares
  (281 -> 286).
- Sol checks (`tests/run.sol --jobs 6`): 50 run, 0 unexpected outcomes;
  compile-budget passes with `pos1` at 75.58 GB (+9.5%), `hello` 2.61 GB
  (+5.4%) and `std-live` 10.47 GB (+8.4%).

## What is left of the erased lowering

The 76 functions on the posix corpus still lowered from erased Core:

- 48 for owned maps, in `tests/std/map`, `hashmap`, `ownedmapfold` and
  `examples/ideal/report`: the erased owned-map workers `$worker.mapown.*`
  (34) and their return twins (9), and the five functions that call them
  (three `main`s, and `report` and `extensions`).
- 10 for list literals in `examples/printers` and `printer-host`: a `Cons`
  twin and `stopSource` in `std/browser`, and `attach`, `sync` and
  `syncHost`, which call them.
- 9 in `examples/swarm`: `tickRecords`, `tickCols`, `tickCaptured`, their
  return twins, `swarmOf`, `records` and `bitesIn`.
- 9 that the erased optimizer changes, in `examples/ideal/buffer`,
  `tests/base/intovf`, `vecshape` and `tests/pipeline/vec_callback_kinds`.
