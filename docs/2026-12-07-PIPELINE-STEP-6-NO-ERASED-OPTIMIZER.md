# Pipeline consolidation, Step 6 slice 6t: no erased optimizer, and where Step 6 ends

7 December 2026. Branch `pipeline-consolidation`.

## What changed

- Emission no longer runs an optimizer over the erased program. The two
  rewrites that were left of it (let normalization and string building) are
  the typed plan's own (`Codegen.planRewrites`), and the functions emitted
  come from the plan, so the erased copies of those rewrites changed no
  code. On the ARC profile both were already off.
- `Core.Opt.Pipeline` is no longer a compiler module. It moved to
  `tests/Core/Opt/Pipeline.hs` as an oracle: `tests/LowerTyped.hs`,
  `tests/OptRegression.hs` and `tests/CorePipeline.hs` compare the plan's
  rewrites with it and keep its trap-order regressions.

- `FPR_TYPED_IR` (`dump`, `dumplowered`, `eval:`) reports the functions the
  emission lowered and simplified. It used to lower the erased program a
  second time for the report, which only matched the emitted code while the
  erased optimizer ran. The check `str-interp-pieces` reads this dump and
  caught it.

## Still lowered from erased Core

- Vector kernel callbacks: `Codegen.emitSpecs` lowers the callbacks a
  kernel inlines from the erased program (`lowerProgram`). They no longer
  get the erased let normalization or string building. No kernel in either
  corpus changed.
- The ARC profile's program (below).

## Checks

- Code is byte-identical to slice 6s on the posix corpus (151), the QOS
  corpus (161), `examples/pos1.fpr`, and `tests/builtin_arc.fpr` on the
  builtin and builtin ARC profiles. `codegenRev` stays 290.
- 60 unit suites pass. Sol checks: see the commit.
- pos1 compile allocation: 71.46 GB (6s: 71.57 GB; the step's starting
  baseline: 68.98 GB, so +3.6%).

## Step 6 against its gate

The status page (`2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md`) asks for
four things. Where each stands:

| Asked | State |
|---|---|
| Remove plan-vs-erased diffing and `tgtTypedCompare` | Done (6s). |
| `Core/Opt/Pipeline.hs` out of the native pipeline | Done (this slice). |
| ARC through `Codegen.LowerTyped`, delete `Codegen/Lower.hs` | Not done as written. No function is lowered twice and no profile falls back, but ARC's program is still the Core that `Arc` writes after representation selection, lowered by `Codegen.Lower`. `Codegen.Lower` is also the emission core the typed lowering delegates to, so it cannot be deleted without moving that core. Porting ARC ownership to typed Core is its own project. |
| Retire `Core.Typed.Erase` if nothing needs it | Still needed: emission reads the erased program for vector kernel sites, callback kinds, static data and notes, and Sol reads erased Core. |

Gate: one authoritative path holds for every profile but ARC (typed Core,
plan, `LowerTyped`, SSA); ARC has one path too, but through ownership Core.
The comparison is gone and no second lowering runs. pos1 still allocates
3.6% more than at the step's start; where that goes was not profiled here. Profiles checked
green: hosted (posix corpus), QOS corpus, builtin, builtin ARC. RV32 (bare-metal) gives
identical code on `tests/pipeline/typed_lower_s1.fpr`, every function
typed; it was not run on a board in this slice.
