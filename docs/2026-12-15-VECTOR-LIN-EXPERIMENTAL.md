# Vector.Lin.Experimental: the Int-only kernels

15 December 2026. Decided by Jack as audit item N5; this is the record of what moved and what did not move cleanly.

## What moved

Twenty-two Int-only `Vector.Lin` kernels are now `Vector.Lin.Experimental.<name>` and are outside the 1.0 API:

`iota`, `axpb`, `shr`, `minS`, `maxS`, `ges`, `eqS`, `zipAdd`, `zipSub`, `zipMul`, `zipDiv`, `zipMin`, `zipMax`, `zipLt`, `zipEq`, `dot`, `scale`, `absv`, `gather`, `blend`, `slice`, `burst`.

The generic `Vector.Lin` operations (`map`, `fold`, `filter`, `fromList`, `toList`, `dup`, `free`, and the rest) are unchanged.

The rename covers the builtin table (`compiler/Infer/Builtins.hs`), the runtime symbols (`fpr_g_Vector_x2eLin_x2eExperimental_x2e<name>` in `runtime/vec.c`), Sol (`Preamble.hs`, `VM.hs`, `VM/Vector.hs`, `sol/lib/matrix.sol`), `core/prelude.fpr` (`Sys.loopWith` uses `iota`), the examples, the LSP data and the tests. Optimiser and codegen matches on the `Vector.Lin.` prefix (`FieldWorkers.hs`) still match the new names, so no pass needed a change.

## Why this namespace

- The repository has no convention for experimental names. `Experimental` is visible at every call site, so a program that uses a kernel says so.
- N4 forbids a privacy marker, and a leading underscore does not parse anyway.
- N5 and the no-legacy rule forbid an alias, so the old names are unbound. The error names the new home through `removedBuiltins` (`compiler/Infer.hs`); that is a diagnostic, not a name in scope. Test: `tests/conformance/vector-lin-kernel-moved`.

## What did not move cleanly

- `dot` and `scale` are in the builtin table but have no native runtime symbol: a native program that names either fails to link (`undefined reference to fpr_g_Vector_x2eLin_x2edot_call2`). This is true on main before this change. Sol runs both, through `VecOps.(*)` and `VecScale.(*)`. The rename keeps that behaviour; fixing the native side is a separate piece of work.
- `zipDiv` returns 0 when the divisor is 0 (`runtime/vec.c`), and `gather` returns 0 for an out-of-range index. Both conflict with N6 (a defined result for division by zero and out-of-range access is a refusal or a trap, not a silent 0). They stay as they are inside the experimental namespace and the comment above the kernels says so. Resolving them is N6 work ([proposal](2026-12-25-INDEXING-PROPOSAL.md)).
- Sol has only five of the 22 kernels (`zipAdd`, `zipSub`, `zipMul`, `dot`, `scale`), so a program that uses another kernel runs natively and not under Sol. The known-failures row `conformance:sol:vector-pipeline-captures` is unchanged apart from the name in its reason.
- `I32`/`I64` `shr` and `shrU` are different functions and were not renamed.

## Tests

- `tests/conformance/vector-lin-experimental`: run-and-print with `zipAdd`, `zipSub` and `zipMul` (native and Sol).
- `tests/conformance/vector-lin-kernel-moved`: the old spelling is refused, naming the new one.
- Every renamed test and example gives the same `fpr check` result and, for the seven programs run, the same output as main.
