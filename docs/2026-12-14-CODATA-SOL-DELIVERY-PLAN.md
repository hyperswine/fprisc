# Codata, shared typed Core and shared SSA

14 December 2026. Proposed delivery order against main at `e9e8f90f`.
This coordinates the [codata proposal](2026-12-13-CODATA-PROPOSAL.md)
and [Sol lowering and JIT plan](2026-12-09-SOL-TYPED-CORE-SSA-PLAN.md).
Use their phase IDs for individual changes. Rebase the work on the Sol
inspection changes in `5039952f` if those land first.

## 1. Establish the comparison before changing semantics (T1, T0, J0)

Extend [conformance.sol](../tests/sol-checks/conformance.sol) to enumerate
the same cases once for native POSIX and Sol. At this revision there are
98 programs. Discover the count on every run. Keep the native gate intact.

- Compare each backend with the expected bytes and exit status. For a
  refusal require a compile failure with the expected diagnostic, never a
  runtime failure. Check warning fixtures separately. Record unsupported
  cases by backend and reason. Fail on new differences and stale exceptions.
- Start T0 with a same-lowering control. Run deterministic scripts in fresh
  directories and compare stdout, exit status, diagnostic category and
  resulting files. Preserve the order of effects and deferred jobs. Compare
  normalized bytecode separately, ignoring generated IDs. Use fixtures for
  external actions so comparison cannot publish anything twice.
- With GPU disabled, measure JIT off and on for jit, bench, mlpipe and
  physics. Record host, revision, input, 30 samples, median, cache state,
  compilation, argument conversion, kernel time and fallback counts.
  Separate cold compile and warm execution. Include a small script and a
  larger project script as startup controls.

Exit when every fixture is accounted for and a deliberately changed output,
refusal and effect order each fail the comparison. Publish the mismatch
table and timing JSON to prioritize the shared SSA migration.

## 2. Share checked evidence and add suspensions (T2, T3, P1)

Keep script execution unchanged while retaining inference evidence behind
`SOL_TYPED_CORE`. Give each execution block one identity before inference.
Preserve result bindings, immediate stages, diagnostics and cache isolation.
Use the four statements in deferred_publish.sol as a regression case.

Add contextual `delay` and `force` with a distinct `Inf a` type. Check
ownership before lowering to closures. Use the same frontend rules on
native and Sol. Start with call by name. Verify zero effects before forcing,
two evaluations on two forces and no implicit forcing on pattern matching.
Reject linear captures through aliases, aggregates and handlers. Existing
identifiers named delay or force must keep working. This slice can ship
without admitting any new safe recursive definition.

## 3. Bring up typed script lowering and guarded producers (T4, P2)

Use the shared checked pipeline, an explicit subset of passes and Sol's
layout for erasure. Keep bytecode, VM and transaction boundaries stable.
Run old and typed Sol lowering side by side on fixtures before changing
the default. Do not create a second optimizer.

For `CoType`, check resolved constructor fields and productive recursion
in the shared safety checker. Start with direct producers. Only a returned
recursive field containing a delayed continuation earns a guard. Keep
finite consumer measures and unsafe-callee propagation. Never derive a
work or memory bound from productivity alone.

Require native, existing Sol and typed Sol to print [10, 11, 12] for
take 3 (naturals 10), forcing exactly two tails. Include imported
constructors. Reject strict fields, negative occurrences, immediate
forcing, hidden calls, skip (bad n) and any unguarded branch. Invalidate
cached checks when the proof rules change.

## 4. Complete the language slice and switch scripts (P3, P4, T5–T9)

Add handler continuations, then mutual producers. Reject any cycle left
after removing guarded edges. Test six counter replies, reset, empty input,
even/odd and an unguarded subcycle. Put finite consumers in std/codata.
Keep byte streams separate.

Move structure specialization to checked recipes. Switch scripts only
after parity, native pipeline regressions, ownership, measures, cost and
Sol transaction tests pass. Proposed budget is at most 10% median startup
regression on the same host. Investigate outliers before switching.
Port callback specialization and the incremental REPL, preserving reuse
counts. Inventory untyped scripts and migrate or explicitly retire that
mode before deleting old lowering. Keep the previous implementation as a
test oracle for at most one release after the switch. Require zero remaining
importers before removal.

## 5. Share SSA between native FP-RISC and the Sol JIT (J0–J5)

**Delivery update, 14 December 2026.** The Sol stack JIT has been removed.
See the [execution checks and measurements](2026-12-14-SOL-SSA-RETIREMENT.md)
for the rollout evidence and remaining limits on type evidence.

Both compilers use one typed Core pipeline and one low-level SSA
representation, [Codegen.IR](../compiler/Codegen/IR.hs). Native compilation
emits artifacts. Sol keeps its bytecode interpreter and compiles eligible
pure kernels to machine code in memory. The two paths share verification,
optimization, allocation and instruction encoding.

1. After J0, lower an integer map from JitCore into Codegen.IR. Verify and
   evaluate it with the shared tools. Extend coverage to the remaining
   kernels. This work can proceed alongside typed Core and codata.
2. Model Sol fuel, checked overflow and interpreter fallback explicitly.
   Compare native behavior with the native baseline and Sol behavior with
   the interpreter, including unused results that can still trap. Enable
   shared passes individually under the appropriate profile.
3. Exercise the shared allocator and encoders with Sol's ABI on ARM64 and
   x86-64. Check spills, numeric boundaries and fallback. After T6 and J2,
   compare checked binder types against JIT inference before retiring it.
4. Switch only after parity, native regression checks and J0 performance
   gates pass. Remove the stack JIT after the switch. If timing regresses,
   keep the existing default while improving the shared implementation.

J0 determines priorities and rollout timing. The shared architecture is
settled. See [the detailed SSA contract](2026-12-09-SOL-TYPED-CORE-SSA-PLAN.md#shared-ssa-contract)
for phase dependencies and acceptance tests.

## First review

Review T1, the T0 control and J0 together. The key decisions are which
differences are language bugs, whether typed lowering can proceed without
changing script behavior, and whether a faster kernel can materially improve
whole-script time. No compiler default changes in this review.
