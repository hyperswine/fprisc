# Pipeline consolidation, Step 6, slice 6n: a list literal answered is a Cons product

7 December 2026. Branch `pipeline-consolidation`. Fourteenth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6m](2026-12-07-PIPELINE-STEP-6-KERNEL-SITES.md).

## Result

- Typed product returns (`Core.Typed.ProductReturns`) now take a function
  whose every result is a list literal of one element or more. The literal
  is its first cell: a product of the constructor `Cons` with two fields.
- The twin `$worker.ret2.NAME` writes the literal as that cell (`consCell`):
  `[a, b, c]` becomes `Cons a [b, c]`, answered in registers. The rest of
  the list is built as before.
- A site of a product of two fields or more may now have arms of other
  constructors of the type, as a one-field site already could. They never
  run, and the site leaves them out (`dropOthers`, `dropOtherReads`). The
  case TRMC writes for an inlined `List.append` has a `Nil` arm and a
  `Cons` arm; the `Nil` arm goes. A clause of an inlined clause function
  whose pattern is another constructor is still not a site.
- `stopSource` in `std/browser` answers `[a, b, c]`, and `attach`, `sync`
  and `syncHost` append to it. The erased `PairReturns` made
  `$worker.ret2.stopSource` and `$worker.ret2.Cons` for them. Both now come
  from typed Core, and the std/browser unit has no function left on the
  erased lowering (76 of 76 typed).
- posix corpus: functions lowered from erased Core 58 -> 48. The erased
  pass makes no return twin for a list literal any more.
- Two programs change: `examples/printers` and `examples/printer-host`.
- codegenRev 286 -> 287.

## Verification

- `make unit-tests`: all 59 suites pass. `TypedProductReturns` has four new checks
  on `three a = [a, a, a]`: it is admitted as a `Cons` product, its twin
  writes `Cons a [a, a]`, a case over a local that holds its call with a
  `Nil` arm is a site, and the site calls the twin without the `Nil` arm.
- posix corpus, at codegenRev 286 against slice 6m: 149 programs
  byte-identical, the two above changed, 0 failures.
- QOS corpus, at codegenRev 286 against slice 6m: all 161 programs
  byte-identical, 0 failures.
- A probe that prints `B.mediaWithReconnect` with the settings `printers`
  uses (it reaches `stopSource` five times), built with slice 6m's
  compiler and with this one: the same 4,357 bytes.
- Benchmarks were not rerun: no benchmark uses `std/browser`, and no other
  corpus program changed.
- Sol checks: 50 run, 0 unexpected outcomes. `compile-budget` passes: pos1
  75.62 GB (+9.6%), hello 2.61 GB (+5.4%), std-live 10.47 GB (+8.4%).

## What is left off the typed path

The 48 functions lowered from erased Core on the posix corpus are all of
the owned-map family (`Reuse.ListSpine`'s `mapown` walkers, loops,
entries, regions and cycle twins, their return twins, and the functions
that call them): `tests/std/map`, `hashmap` and `ownedmapfold`, and
`examples/ideal/report`. The `treemap` benchmark has them too, and the
`sim` benchmark has the list-spine family.
