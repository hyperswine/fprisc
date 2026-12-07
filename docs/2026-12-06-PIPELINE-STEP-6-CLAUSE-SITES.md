# Pipeline consolidation, Step 6, slice 6k: product sites in inlined clause functions

6 December 2026. Branch `pipeline-consolidation`. Eleventh slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6j](2026-12-06-PIPELINE-STEP-6-ONE-FIELD-RETURNS.md).

## Result

- `examples/inventory` writes its replies through a clause function that
  takes a pair apart in its parameter:

      also (m, cs) more = (m, List.append cs more).
      ... also (say m3 sid "deleted {it.name}") (setLocals ... :: Nil)

  Inlined, `also` is a clause match over both of its parameters at once
  (`Match (FunctionMatch "also") [t, more]`), with `t` bound to the call of
  `toast` that `say` became. Typed product returns took a local as a site
  only when `case` matches read it, one scrutinee at a time, so the call of
  `toast` built its pair. The erased `PairReturns` twinned `toast` there,
  and `delete`, `save`, `password` and the field worker of `addMember` were
  lowered from erased Core, with erased twins of their own.
- Now a local is also read only by its fields when it is one parameter of a
  clause match whose clauses take it apart at that parameter, or do not
  look at it (`Core.Typed.ProductReturns.readable`), for products of two
  fields or more. No other parameter may read it. The binding then calls
  the twin, as at any other site, and the typed lowering matches the
  clause's pattern against the twin's registers (clause and `case` arms go
  through the same `planMatchPat`).
- The wasm actors have the same shape: `turn (w, ran) a = runActorSlice w a
  |> joined ran` with `joined ran (w, a) = (w, a :: ran)`. The call of
  `slice` is now a site, and `turn` and `runRound` are typed.
- The same rule finds sites that no erased pass twinned: a `Map` (three
  fields) answered by `std/map`'s `fromList` or `insertAllGo` and taken
  apart by an inlined `size (Map _ n _)`, `get k (Map cmp _ t)` or
  `insert k v (Map cmp n t)`; `byName` in `examples/wasm/wasmvm`; and a
  local function of `tests/std/hashmap`'s `main`. Each such call no longer
  builds its `Map` cell. The twins repeat their function's body, and the
  originals stay emitted, as for every twin.
- posix corpus:
  - functions lowered from erased Core: 176 -> 165;
  - functions kept because they call a worker an erased pass made:
    89 -> 79;
  - return twins made by the erased `PairReturns`: 27 -> 22 (the four in
    `inventory` and `slice`);
  - allocation sites in the program text: 90,493 -> 90,497. The four new
    sites are in the new twins: `fromList` builds the empty map it starts
    from, and the other bodies copy one allocation each from the function
    they twin.
- Five programs change: `examples/inventory`, `examples/wasm/calc` and
  `wasmtest`, and `tests/std/hashmap` and `map`.
- codegenRev 284 -> 285.

## Verification

- `make unit-tests`: all 58 suites pass. `TypedProductReturns` has four new
  checks: a clause match that takes the product apart at one parameter is a
  site and its binding calls the twin; a clause that binds the product
  whole, or a clause match over the product at two parameters, is not a
  site.
- A program with `also`, `toast` and `delete` as above, built with call
  regions off (`FPR_NO_CALL_REGIONS=1`, so that the calls are sites): with
  slice 6j two of its 22 functions are lowered from erased Core, with this
  slice all 22 are typed; both builds print the same.
- posix corpus, at codegenRev 281 against slice 6j: 146 programs
  byte-identical, the five above changed, 0 failures.
- `tests/std/hashmap` and `map`, built and run: output as in their
  `.expected`. `examples/wasm/calc` (with no arguments, and with two
  expressions) and `wasmtest` (57 of 57 cases pass) print what they printed
  with slice 6j.
- QOS corpus, at codegenRev 281 against slice 6j: all 161 programs
  byte-identical, 0 failures.
- Benchmarks: 33 of the 34 that link have code sections identical to slice
  6j's. `tests/bench/apps/treemap_hashmap` uses `std/map` and changes; it
  prints the same and runs in 0.72 s with either build.
  `tests/bench/workers.fpr` does not link, as before.
- Sol checks: 50 run, 0 unexpected outcomes.

## What is left of the erased return twins

The 22 twins the erased pass still makes on the posix corpus:

- 4 for list literals, in `examples/printers` and `printer-host`: a `Cons`
  twin and `stopSource` in `std/browser` in each (slice 6i).
- 15 for walkers of planned loop regions: `namedAtoms` in `std/view` (6),
  and the twins of the erased owned-map walkers `$worker.mapown.walk.*`
  (9). Typed product returns leave planned loop members out (slice 6a).
- 3 in `examples/swarm`: `tickRecords`, `tickCols` and `tickCaptured`.
