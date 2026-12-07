# Pipeline consolidation, Step 2: the last erased-only rewrites

5 December 2026. Branch `pipeline-consolidation`. Step 2 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
plus the erased specializer that [Step 1](2026-12-05-PIPELINE-STEP-1.md) found
still live.

## Result

- **String building is in the typed plan.** The plan a function is emitted
  from now builds `$strcat3` / `$strcat4` / `$strcatT` chains and folds
  adjacent literals itself, so a function that only the string pass touched is
  emitted directly.
- **Known calls are resolved before erasure.** A new linked stage,
  `Core.Typed.Resolve.resolveKnownClosed`, does everything the erased
  specializer did to checked bodies. The specializer's walk is deleted and no
  native module imports `Mono` (Sol still uses `specializeFunctions`).
- **Erased vector fusion is deleted** (`Core.Opt.Fusion`, the `FuseVectors`
  pass, `nestPipelinesWithImports`, `optFusion`). It changed nothing.
- **The gate is not met to the letter.** On `examples/logbook.fpr`, functions
  reshaped by the erased optimizer went from 116 to 5, not to 0. The five are
  listed under "What is left"; none is a string, call or fusion rewrite.

`codegenRev` is 269.

## Strings: on the plan, not in `Core.Typed`

The page asked for the string pass in `Core.Typed`. It went one level lower,
into `Codegen.LowerTyped` beside `normalizePlan`, as `buildStringsPlan`.
Reason: the cost and result-size analyses, region placement and the
`Sys.sendConcat` pattern all recognise `strcat` by name on erased Core.
Rewriting the chain before erasure would have needed each of them taught the
combined forms first. On the plan, the rewrite happens after those analyses and
exactly where the erased pass ran.

`Rewrites {rewriteLets, rewriteStrings}` names which of the two plan rewrites a
target wants; `rewriteErased` applies the same pair to an erased definition, so
the comparison in `FPR_TYPED_LOWER_CHECK=1` stays like for like. The erased
`BuildStrings` pass still runs for the functions the optimizer reshapes for
other reasons; it goes with them in Step 5.

Measured on logbook (posix): reshaped by optimizer 116 -> 11, direct
2328 -> 2433. Assembly byte-identical on all 151 posix and 161 QOS programs.

## Known calls

`resolveKnownClosed` runs on linked, closed typed Core after vector fusion and
before TRMC (`Compiler/Compile/Link.hs`; off with `FPR_NO_KNOWN_CALLS=1`). A
binding goes together with its calls when every use is a call that supplies
exactly what is still owed, directly, through an alias, or through a match
column that only binds it:

| Binding | Each call becomes |
|---|---|
| a closure `fn x -> ...` | the call of its code with its captures |
| a linked function applied to fewer arguments than it takes (`g = scale k`) | the full call (`scale k x`) |
| a name for a function (`f = L.sum`, a primitive, a foreign entry) | a call of that function |

Building any of these evaluates nothing and the calls stay where they were, so
nothing is evaluated earlier, later or more often. Arguments of a partial
application that are not local names (a zero-arity global, for example) are
bound where the application stood, so they are still evaluated once and there.
A match column whose argument is such a binding, and whose patterns then bind
nothing that is used, is dropped from the match.

Two rules differ from the earlier `resolveCalls`:

- A departing closure takes every capture along, whatever its type. The
  earlier rule refused captures of type-variable type because a variable may
  stand for an owner. That refusal protects a closure that stays and whose
  captures would get a second lexical use. Here the closure is never built, so
  the captures are read exactly when it would have read them.
- A closure that also escapes keeps the earlier rule: only plain data captures
  may be named again at a direct call.

Conformance case: `tests/conformance/closure-known-calls` (same output with
the stage off).

### How it was shown complete

Same method as Step 1. With the typed stage on, the erased walk was switched
off by a temporary flag and the assembly compared function by function over
the 22 posix and 10 QOS programs the walk had changed. Each remaining
difference was traced to the rewrite the walk still made, and that rewrite was
added to the typed stage: first 65 differing functions in three sample
programs, then 18, then 1, then none. At the end the 32 programs differed in 18
functions, all of the same length: the walk bound each capture to a fresh name,
which only changed which register two values were loaded into. Then the walk
and the flag were deleted.

What remains of the erased step is `Core.Opt.LocalNames.localNames` (50
lines): unique local names for the erased passes that follow, and the copying
of private helpers the bodies name.

## Vector fusion

`fuseCompatibilityWithImports` was replaced by the identity through a temporary
switch and both corpora compiled: 0 of 151 posix and 0 of 161 QOS programs
changed. Deleted, with its unit test of "compatibility owners still compose
callbacks" (there are no compatibility owners since Step 1).

## What changed in emitted code

Against Step 1, over both corpora, 60 distinct functions differ (63 posix and
25 QOS programs contain at least one, mostly through shared std modules):

- 26 are the same length: the register order described above.
- 16 are TRMC workers of one function in `examples/wasm/calc.fpr`, renumbered.
- 1 is shorter (`mkGlobal` in the wasm example, 567 -> 466 lines).
- 17 are longer, by about 45 lines each, for example `fanText` in
  `std/printertelemetry.fpr` (192 -> 316) and `sigOf` in the wasm example
  (212 -> 258). **This is a real cost.** The calls in question are now direct
  before region placement instead of after it, so placement treats them like
  every other direct call that allocates and wraps them in a call region
  (`$callPend` ... `$callLeave`). Memory the callee used is given back at the
  call; the price is the region bookkeeping, and where the call was in tail
  position it is no longer a tail call (`sigOf` -> `withResults`). Before, they
  escaped placement only because they were still closure applications when it
  ran.

## What is left (Step 5)

Logbook, functions the erased optimizer still reshapes: `zipV`, `put`,
`remove`, `wrote` (product passes: the plan builds a constructor where the
optimizer calls `$product.pack2`), and `emit` (a let the worker pass moves
before normalization sees it). These are the worker, reuse and product passes
that Step 5 moves.

## Checks

- `make unit-tests`: 53 suites pass.
- `tests/run.sol --jobs 4`: 50 checks run, 0 unexpected outcomes.
- `FPR_TYPED_LOWER_CHECK=1` on logbook: passes.
- Not run: the QOS sweep (also still owed for Step 1).
