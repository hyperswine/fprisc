# Pipeline consolidation, Step 6, slice 6g: stored lists and nested returns deleted

6 December 2026. Branch `pipeline-consolidation`. Seventh slice of Step 6 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [slice 6f](2026-12-06-PIPELINE-STEP-6-LOCAL-PACKS.md).

## Result

- Two erased passes that no longer changed anything are deleted:
  - `Core.Opt.StoredLists` (363 lines) put the scalar payloads of a
    private list in its spine cells
    ([2026-11-05-BASE-PERSISTENT-LIST-STORAGE.md](2026-11-05-BASE-PERSISTENT-LIST-STORAGE.md),
    [2026-11-05-BASE-AGGREGATE-FIELD-STORAGE.md](2026-11-05-BASE-AGGREGATE-FIELD-STORAGE.md));
  - `Core.Opt.NestedReturns` (214 lines) gave a function that answers a
    product of products one flat packet of words.

  Both ran inside the erased `PairReturns` pass, which only hosted 64-bit
  Base runs. QOS never ran either.
- What only they used goes with them:
  - the storage plans the product parameters carried for them
    (`StorageLayout`, `StorageField`, `storagePlans`, `storageLists`, and
    the producer and reader tables in `Core.Opt.ProductParameters`);
  - the stored-node name `$storage.makeNode` (`Core.Syntax`) and its
    lowering in `Codegen.Lower`;
  - the IR operation `OMakeSpine`, which only that lowering made (`IR`,
    `Dump`, `Eval`, `Verify`, `Simplify`, and the A64, X64 and RV64 code
    generators);
  - the stored-list type id and variant encoding (`Compiler.DataLayout`).
    Each code generator's `makeCell` now takes only a constant variant.
- The erased optimizer no longer takes product parameters, since only
  `StoredLists` read them there. `optimizeCoreWithProducts` and
  `optimizeCoreWithCheckedImports` are gone; `Codegen` calls
  `optimizeCoreWithImports`.
- The C runtime still knows the stored-list type id (`T_STORED_LIST` in
  `runtime/mod.c` and `runtime/xfer.inc`). Compiled code no longer makes
  such a cell. That support is left as it is, because QOS shares the
  runtime.
- The unit tests of the deleted code are removed too: stored lists and
  stored fields (`RegionInterfaces`), nested packets (`CorePipeline`) and
  the spine operation (`TypedIR`).
- 21 files: 883 lines deleted, 47 added. codegenRev stays at 281, because
  the output does not change.

## How the passes were shown dead

The method of the earlier slices: replace the pass by identity, then build
the corpus and compare it with the same compiler that still has the pass.

- `StoredLists` switched off (`storeLists` returned its input): all 151
  posix programs byte-identical with 6f at codegenRev 281, 0 failures.
- `NestedReturns` switched off as well (no nested plans, no adapters): all
  151 posix programs byte-identical, 0 failures.
- In both cases the 34 benchmarks under `tests/bench` that link had code
  sections identical to 6f's (`otool -t`). `tests/bench/workers.fpr` does
  not link in any build, before or after. A binary differs in its UUID
  and signature on every build, so whole files cannot be compared. The
  code sections can, and the comparison does catch real changes: it tells
  the 6f build of `apps/sim` from the 6f build before the pool-reset fix.
  The benchmarks matter because the corpora do not contain them.

Why the two passes stopped firing was not traced. The typed stages that
now run before them (local products and packs, product and variant
returns, field workers, reuse) take the sites the passes used to find, or
change their shape first. The unit tests built such sites by hand on
erased Core, so they passed while the corpus had none.

## Verification

- `make unit-tests`: all 58 suites pass.
- posix corpus with the deletion build: all 151 programs byte-identical
  with 6f, 0 failures.
- QOS corpus (the qos 0121251 snapshot of slice 6f): all 161 programs
  byte-identical with 6f, 0 failures.
- Benchmarks: the 34 that link have code sections identical to 6f's;
  `tests/bench/workers.fpr` does not link, as before.
- Sol checks: 50 run, 0 unexpected outcomes.

## What the erased optimizer still does

Four passes are left in `Core.Opt.Pipeline`: `NormalizeForReuse`,
`ReuseConstructors` (`Reuse.hs`: consuming workers the typed stage does
not make, list spines, elements, owned maps and map lookups),
`BuildStrings`, and `PairReturns`, which now only makes one-level return
twins (including `ret1`, a one-field wrapper answering its field).

On the posix corpus, 265 functions are still lowered from erased Core:

- 119 were made by erased passes: 62 return twins, 34 owned-map workers
  and 23 map lookups;
- 132 call a worker an erased pass made;
- 14 were reshaped by a late erased pass.

The return twins have these causes:

- A copy that callback specialization made of a walker still keeps some
  values of its caller: an entry code with captures. Typed product returns
  take an entry code only when it has none (join points with captures
  have been taken since slice 6e). In `tests/std/mutmap.fpr`,
  `$typed.mono.step.8` has 2 captures and 3 parameters. Its typed twin is
  never made, so the erased pass makes one. The same holds for
  `tests/std/fixedmap.fpr` and, it seems, the `$typed.mono.main.*` twins
  of `tests/std/map.fpr`.
- A list literal bound to a local whose first cell is taken apart later
  (`$worker.ret2.Cons`, 17 copies: `invokeWrap`, `program` and `console`
  in `std/browser`). Erasure writes a list literal as calls of `Cons`, and
  the erased pass twins `Cons`.
- Recursive walkers that are members of a planned loop region
  (`namedAtoms` in `std/view`, and twins of the erased owned-map walkers).
- One-field wrappers (`ret1`), which typed product returns do not make
  (they start at two fields).
- A few functions in examples (`save`, `delete`, `password`, `tickRecords`
  and others) whose cause is not yet known.

The next slice starts with entry codes that have captures.
