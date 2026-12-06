# Pipeline consolidation, Step 6, slice 6e: product twins of join points

6 December 2026. Branch `pipeline-consolidation`. Fifth slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6d](2026-12-06-PIPELINE-STEP-6-CASE-SITES.md).

## Result

- A function whose result comes through a join point now gets a typed
  product twin (`Core.Typed.ProductReturns`). Clause functions with guards
  have join points. Until now only the erased `PairReturns` twinned them;
  it now twins no join point.
- A call that passes a record with more fields to a parameter open in its
  row (`r : { a : Int | p }`) is now a site. The check that a call is one
  instance of an entry's types (`fits`) now lets a row variable stand for
  the extra fields. Field workers and variant returns use the same check.
- The erased reuse pass no longer writes a typed return twin's result over
  a dead cell (see "A bug the first corpus run found").
- posix, against 6d rebuilt at the same codegenRev:
  - erased product twins of ordinary functions: 107 -> 13; of join points:
    25 -> 0;
  - functions kept on erased Core because they call a `$worker.`:
    220 -> 165;
  - 0 failures; 133 of 151 programs byte-identical; allocation sites
    89,759 -> 90,502; emitted assembly 17,532,818 -> 17,631,257 lines
    (+0.56%). The new sites are in new copies. Allocations made at run
    time went down in every changed test measured (see "What differs").
- QOS: 0 failures; 153 of 161 programs byte-identical; allocation sites
  173,776 -> 173,765; emitted assembly 23,327,031 -> 23,327,397 lines. The
  functions kept on erased Core are the same (15 untyped, 9 that call a
  worker).
- Benchmarks: 19 programs from `tests/bench`, `tests/bench/clbg` and
  `tests/bench/apps` give the same output; times are 0.90 to 1.08 of
  slice 6d's, within the noise of a loaded machine.

## Join points

Closure conversion (`Core.Typed.Close`) gives a match whose arms have
guards a join point: the rest of the match, tried when a guard fails, is a
`JoinCode` entry, and each arm that falls through jumps to it
(`JoinCall label captures arguments`). The join point reaches the
function's locals as captures, by position. A jump was not a leaf
`answersClosed` knew, so such a function had no answer and was never
admitted.

Now:

- a join point is an entry, like the function and its code without
  captures. Its leaves are classified as the function's are.
- a jump in result position is a leaf that answers what the join point
  answers. A function whose result comes through a join point is admitted
  when the join point is.
- the twin of a join point is a join point with the same captures and
  parameters, `$worker.retN.$typed_join_...`. It is made when a twin that
  jumps to it is made: a site reaches the join point through the
  function's twin.
- in a twin, a jump to a join point whose twin is made goes to that twin,
  with the same captures and arguments.

A join point without parameters already has a dummy one (Close gives it),
so it is not taken for a constant. Lowering needed no change: the typed
lowering lowers a jump as a call of the join point, and a `$worker.retN.`
name answers N registers.

## Open records at call sites

Before a call is redirected to a return twin, a field worker or a variant
twin, `fits` checks that the call's argument and result types are one
instance of the entry's types. It bound type variables only, and a record
type had to be the same type. `both { a = x, c = x }`, with
`both : { a : Int | p } -> (Int, Int)`, did not fit, so it was not a
site. `fits` is now `Type.Relation.instanceOf` over the entry's type and
row variables: a row variable stands for the fields the record has beyond
the entry's. An entry with captures still needs the entry's own types.

Field workers are made before product returns, so this change alone made
new field workers. One is `$worker.fields.update` of `std/mqtt`'s
`update`, which 6d did not make.

## A bug the first corpus run found

The first posix run failed five programs: the erased lowering refused the
twins of `std/transport`'s `writeGo` and `someGo`, of `std/mqtt`'s `next`
and one of its join points, and of `printer-telemetry`'s `connected`, which
`printer-host` imports ("a product value requires a private product
entry").

The erased reuse pass (`Reuse.hs`) still runs after erasure, for consuming
workers, list spines and owned maps. It had written each twin's result over
a dead cell. In `writeGo`'s twin, `(Err (reason, sent), next)` was written
over the tuple that the inlined `failed` returned. A twin answers its result
in registers, so there is no cell to write. The rewrite also meant the twin
had changed after erasure, so it was lowered from erased Core, and that
lowering has no product form for a `$reuse.fresh` result.

The typed reuse pass (`Core.Typed.Reuse`) already leaves twins alone. The
erased pass now does the same for every `$worker.ret` function, and
`ReuseCheck` checks it. 6d did not show this because:

- `PairReturns` makes its twins after the reuse pass;
- none of 6d's typed twins had a dead cell of its result's shape in reach.
  The 6d corpus had no such failure.

## What differs

| erased-only functions, posix | 6d | 6e |
|---|---|---|
| kept for a `$worker.` call | 220 | 165 |
| kept for a late erased pass (`optimized`) | 29 | 29 |
| product twins of ordinary functions | 107 | 13 |
| product twins of monomorphic copies (`$typed.mono`) | 18 | 16 |
| product twins of join points | 25 | 0 |
| product twins of field workers | 6 | 1 |
| product twins of owned-map walkers | 9 | 9 |
| owned-map walkers (`$worker.mapown`) | 34 | 34 |
| map lookups (`$worker.maplookup`) | 22 | 22 |

18 programs differ. All of them have more allocation sites; the largest
rises are `printer-host` (8,324 -> 8,580), `mqttpump` (726 -> 835),
`printer-telemetry` (1,433 -> 1,532) and `inventory` (7,071 -> 7,162). The
new sites are in new functions, as in 6d. `std/mqtt`'s `next`, `flush`,
`step` and `incoming` and `next`'s join points now have twins, which are
copies, and the module unit still emits the originals for its importers.
In `mqttpump`:

- 103 of the 109 new sites are in functions 6d did not have;
- the other 6 are refill calls in `apply` and its twin. `apply` now calls
  `flush`'s twin, and its two shared bump-refill helpers became direct
  refill calls, as in slice 6c. The function is 115 lines shorter.

Allocations made at run time, from cost-probe builds (`FPR_COST_PROBE=1`
at build time, `FPR_COST_REPORT=1` at run time):

| test | 6d | 6e |
|---|---|---|
| `tests/std/mqttpump` | 194 | 183 |
| `tests/std/transport` | 656 | 641 |
| `tests/std/cameraframe` | 1,498 | 1,492 |
| `tests/std/httpclient` | 22,495 | 22,455 |
| `tests/std/mqtt` | 79,075 | 79,049 |
| `tests/std/http` | 101,583 to 101,589 | 101,584 to 101,604 |

`http`'s count varies from run to run with both builds: it runs actors.

## What is still made on erased Core

The 13 product twins of ordinary functions still made by `PairReturns`:

- `Cons`, the constructor stub, in 8 programs. Only erased Core has
  constructor stubs.
- `std/browser`'s `stopSource` (2 programs). Its result is a list literal,
  which typed product returns do not take apart.
- `examples/wasm/actors`' `slice`. The erased pass redirects its call in
  `turn`, whose result goes through `|>` to `joined`, which takes it apart.
  On typed Core that call is an argument, not a site.
- `tally` and `adjust`, which answer one field. Typed product returns
  start at two.

Of the 16 twins of monomorphic copies, 14 are in the `std/map` tests
(`fixedmap`, `mutmap`, `ownedmapfold`, `map`). In `mutmap`, the copies of
`step` and `stepS` are themselves kept on erased Core for a `$worker.`
call. The other two twins answer one field.

## Verification

- `make unit-tests`: all 58 suites pass. `TypedProductReturns` adds checks:
  - clauses with a guard share their rest through one join point;
  - the function and the join point are admitted with the same product;
  - the join point's twin is a join point with the same captures, and the
    function's twin jumps to it;
  - nothing is made where no site reaches;
  - a site of such a function calls its twin;
  - a call that gives a row-open parameter more fields is a site, and calls
    the twin.

  `ReuseCheck` adds two checks: a return twin keeps its body, and the
  function it is a twin of still reuses.
- Sol checks: 50 run, 0 unexpected outcomes (std golden 64 cases,
  conformance 29 cases; `compile-budget` passes).
- posix corpus: 151 programs, 0 failures. QOS corpus: 161
  programs, 0 failures.
- Benchmarks: same output on all 19 programs, 5 timed runs each against
  slice 6d.

## What Step 6 still has to do

1. Product twins of loops with planned regions. Loop regions are still
   settled from the plan at emission, on erased Core.
2. The owned-map and list-spine rewrites and the map lookups on typed Core.
   Then `Core.Opt.PairReturns`, `StoredLists` and `NestedReturns` can go,
   with the residue above: constructor stubs, list literals, one-field
   results, products passed to a function that takes them apart.
3. `LocalPacks`, and the 29 functions changed by a late erased pass
   (`optimized`).
4. ARC in `LowerTyped`, then the deletions: `Codegen/Lower.hs`,
   `Core/Opt/Pipeline.hs`, the plan-against-erased comparison, and
   `Core.Typed.Erase` if nothing else needs it.

Owed from earlier slices: `ProductParameters` still computes variant
results; bump-refill pools are still planned per destination register;
unreached private copies in the root unit could be dropped after the link
stages.
