# Typed lowering is authoritative where its plan is the lowered Core

1 December 2026. A step of P2 in the
[pipeline roadmap](2026-11-07-PIPELINE-REFACTORING-ROADMAP.md): "First carry
evidence alongside the existing path and check agreement. Then lower checked
functions directly."

## Before

`Codegen.nativeSelect` lowered every function from its erased Core
(`Codegen.Lower`). For a function of the typed class (S1) it also had the typed
lowering's native function (`Codegen.LowerTyped`) and emitted that one only
when it was equal to the erased one. So the typed lowering could not change
what a compile emitted, and every typed-class function was lowered twice in
every compile.

## Now

A typed-class function is emitted from its typed lowering, and its erased Core
is not lowered, when all of these hold:

- the Core its plan stands for is the Core handed to lowering (after the
  optimizer), up to binder names and literal substitution;
- the plan is also the Core erasure gave at the boundary;
- the optimizer did not make it a worker wrapper or reuse a cell in it, and
  region placement did not rewrite it;
- the target is not the ARC profile.

These are the functions for which a difference between the two native
functions was already a compiler error. Every other function goes through the
comparison as before: it is lowered from its erased Core, and the typed
function is used only if the two are equal.

The report line of a unit has a new count, `direct`, the functions of `typed`
emitted without lowering the erased Core.

## The check

`FPR_TYPED_LOWER_CHECK=1` (`tgtTypedCompare`) lowers every function both ways,
as every compile did before, and stops on a difference. The Sol check
`typed-lowering-agreement` compiles three programs cold in both modes and
requires the check mode to pass, with nothing emitted directly, and the two
modes to emit the same assembly. `tests/LowerTyped.hs` covers the four cases
on one function: emitted directly, compared in the check mode, a forged
native function emitted directly without comparison, and the same forgery
reported by the check mode.

The unit cache keeps a unit's assembly, so a cached unit is not compared
again; the check compiles into empty directories.

## Measured

`examples/logbook.fpr`, arm64 macOS, 39 units and the root, cold:

| | functions |
|---|---|
| emitted from the typed lowering | 2,474 |
| of those, directly | 1,446 |
| kept erased: worker wrappers | 85 |
| kept erased: reshaped by the optimizer | 118 |

The assembly of the root and of every unit is byte for byte what the compiler
before this change emits, and what the check mode emits. `codegenRev` is
unchanged.

## Cost

The compiler allocates slightly more than before. A function's plan Core is
now built for every typed-class function, to compare it with the Core handed
to lowering; before, it was read only for the few whose two native functions
differed. `compile-budget` figures against main 091f3ed2:

| program | allocation | peak live |
|---|---|---|
| hello | +0.3% | +3.2% |
| std-live | +0.1% | +0.5% |
| pos1 | +0.2% | +1.5% |

hello goes from +22.6% to +23.0% over its recorded baseline, which it was
already over on macOS.

## What is left

The 1,028 typed functions that are still compared differ from their plan only
in ways the erased lowering does not see, mostly a variable alias the
optimizer substituted or a let it moved (`Core.Alpha.diagnosticNormal`
describes both). Emitting those directly needs evidence that the typed
lowering gives the same function for them, which the check mode can collect.
The worker, reuse, placed and optimized classes wait for the typed optimizer
(P3 and P4). `Codegen.Lower`'s walk over Core can go only when those are done.
