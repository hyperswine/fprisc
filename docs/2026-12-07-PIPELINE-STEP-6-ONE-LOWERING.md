# Pipeline consolidation, Step 6 slice 6s: one lowering per function

7 December 2026. Branch `pipeline-consolidation`.

## What changed

A compile now lowers every function once, from its typed lowering. The
erased lowering is no longer a fallback and nothing is lowered twice.

- `Codegen.nativeSelect` takes `Maybe` typed lowerings. With `Just`, every
  emitted function must have a typed lowering that stands; one that does
  not is a compiler error (`typed-ir: no typed lowering stands for: NAME`).
  With `Nothing`, the program is Core to lower as it is. Two callers pass
  `Nothing`: the ARC profile, whose program is the Core its ownership pass
  wrote, and the IR unit tests.
- The comparison mode is gone: `tgtTypedCompare`, `FPR_TYPED_LOWER_CHECK`,
  the `decide` classification (worker, reuse, optimized, placed, absent,
  disagree) and the `reference` program handed to emission for it.
- `FPR_NO_TYPED_LOWER` (`cgTypedLower`) is gone. There is no other lowering
  to switch to.
- `Compiler.Native.TypedLowering` keeps `typedFunctions` only. `check`,
  `stagesNote` and `firstDifference` are deleted, with the diagnostics that
  read them (`FPR_TYPED_LOWER_OPTIMIZED`, `_KEPT`, `_STAGES`, `_SHOW`).
- `Codegen.LowerTyped.rewriteErased` is deleted.
- The report line is now
  `# typed lowering: s1=N typed=N variant=N regions=N core=N refused=N`.
  `core` counts functions lowered from handed-over Core (ARC only).
- The Sol check `typed-lowering-agreement` is deleted: it compared the two
  modes. `decline-census` reads the new fields.

12 files, 96 lines added, 423 deleted.

## What did not change

- `Codegen.Lower` stays. It is the emission core the typed lowering
  delegates most nodes to, the lowering of ARC's ownership Core, and what
  the IR unit tests lower Core with. Only its role as a second lowering of
  the same function is removed.
- ARC ownership (`Arc`, `Arc.Products`, `Arc.Uniform`) still runs on Core
  after representation selection. It has not been ported to typed Core.
- The erased program is still built and optimized for each unit. Emission
  reads it for vector kernel sites, the standing test, data and names.
  That is where the remaining compile-budget overhead is.
- `tests/LowerTyped.hs` still checks, function by function, that the typed
  lowering equals `Codegen.Lower` on the erasure. That is a unit-test
  oracle, not a pipeline stage.

## Checks

- Before the change, a build with the fallback made a hard error ran the
  50 Sol checks with 0 unexpected outcomes and no function reaching it.
- 60 unit suites pass.
- Code is byte-identical to slice 6r on the posix corpus (151 programs) and
  the QOS corpus (161), on `examples/pos1.fpr`, and on the ARC fixture
  (`tests/builtin_arc.fpr`, bare-metal builtin).
- pos1 compile allocation: 71.57 GB, unchanged (the comparison never ran in
  a default compile). `codegenRev` stays 290.

## Vector kernel callers

Native selection now gives each typed function builder its final rewrite
options and primitive table before lowering. Functions with vector kernel
sites used to require a successful ordinary lowering followed by a second
lowering with the kernel symbols installed. Production callers no longer
request either an initial CFG or a reconstructed Core plan. The independent
LowerTyped tests still compare typed and erased lowering.

Six POSIX fixtures covering scalar, F32, record, floating-point record,
map-as and pair-sum kernels produced identical root and imported assembly
before and after the change. All 22 native kernel selections matched.
Kernel callback bodies still pass through the separate path in emitSpecs.
