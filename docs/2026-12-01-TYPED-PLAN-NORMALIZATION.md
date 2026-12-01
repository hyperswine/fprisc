# The typed plan carries the optimizer's let normalization

1 December 2026. Follows
[typed lowering is authoritative](2026-12-01-TYPED-LOWERING-AUTHORITATIVE.md),
which left 1,028 typed functions of the logbook example on the comparison
path because their plan was not the Core handed to lowering.

## What differed

`FPR_TYPED_LOWER_OPTIMIZED=1` now reports the first difference for every
typed function that is not emitted directly, not only for the ones whose
native functions differ. On the logbook example, before this change:

| First difference between the plan and the lowered Core | Functions |
|---|---|
| an alias the optimizer substituted, or a let it floated | 588 |
| a let whose only use is the test of the next conditional | 307 |
| a let sunk into the next binding's value | 79 |
| a let sunk into a projection | 54 |
| a dead let removed | 43 |
| another rewrite (inlining, `strcat` chains, constructor workers) | about 75 |

Nearly all of it is one thing. The match planner binds a scrutinee
(`let s = x in if tag s ...`), as erasure does, and the erased optimizer's
normalization (`Core.Opt.Normalize.normIn`) then removes the binding. The
typed normalizer (`Core.Typed.Normalize`) runs on typed Core, before the
match is planned, so it never sees these lets.

## The change

`Codegen.LowerTyped.normalizePlan` gives the plan `normIn`'s let rewrites,
rule for rule, where the target runs `normIn` (`Codegen.normalizesLiterals`,
the same switch the plan's literal substitution already used, which this
replaces):

- a let of an Int or string literal, or of a local, is substituted;
- a binding used only by the next binding's value sinks into it;
- `let x = a in x` is `a`; a let whose only use is the test of the
  conditional it encloses becomes the test; a let in a test that the arms do
  not name moves outside the conditional.

The plan is then compared with the boundary erasure after `normIn`, in
`Codegen.nativeSelect` and in `Compiler.Native.TypedLowering.check`. So the
statement a direct emission rests on is: the plan is the normalized erasure,
and it is the Core the optimizer handed to lowering.

A plan key is bound once, so `normIn`'s test that nothing rebinds an aliased
name always holds in the plan. Where erased Core does rebind a name and
`normIn` declines, the two Cores differ and the function stays on the
comparison path, which costs coverage and nothing else.

## Measured

`examples/logbook.fpr`, arm64 macOS, 39 units and the root, cold:

| | before | after |
|---|---|---|
| emitted from the typed lowering | 2,474 | 2,480 |
| of those, directly | 1,446 | 2,315 |
| kept erased: reshaped by the optimizer | 118 | 112 |
| kept erased: worker wrappers | 85 | 85 |

The assembly of the root and of every unit is byte for byte what the
compiler emitted before. `codegenRev` is unchanged.

## What is left

165 typed functions are still compared and 112 keep the erased lowering.
Their first differences are rewrites of the erased optimizer that have no
typed counterpart yet: inlined applications (66), `strcat` chains joined into
`$strcat3` and its kin, lets sunk across those, and constructor workers.
These are roadmap P4 proper (one typed implementation of inlining and
normalization) and P3 (workers).
