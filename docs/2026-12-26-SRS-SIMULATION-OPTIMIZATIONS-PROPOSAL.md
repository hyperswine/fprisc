# Faster SRS simulations on the Sol VM

**Proposal · 26 December 2026**

Keep `./fpr srs run model.srs` as the whole workflow. At load time, share
matching work across rules and generate compact Sol Core. Start executing
bytecode immediately. For a long simulation, compile repeated numerical
work through Sol's existing JIT when the savings justify the conversion.
A small symbolic model should pay no native compilation cost.

The first experiment is to reduce the number of VM calls per step. The
second is to run a whole collection update in one Sol call. Measure them
separately so a faster matcher gets credit even on a machine without a JIT.

## Where execution spends work today

[Bytecode.hs](../sol-vm/SRS/Bytecode.hs) lowers each rule to a closed Sol
function and calls `compileProg`. A term is a tagged value with arity and
a string symbol. The adapter caches the last encoded input by identity,
calls `execFn` for a candidate and decodes a successful result.
It constructs a VM environment with the JIT disabled.

[Engine.hs](../sol-vm/SRS/Engine.hs) already rejects implausible shapes
and reuses normalized subterms when rebuilding equation results. It still
walks rule lists, owns reduction limits and normalizes each successor.
Both matchers share this driver, so comparing them alone can miss a driver bug.

[HandJIT.hs](../sol-vm/Sol/HandJIT.hs) recognizes particular list and
vector operations with pure arithmetic workers. Its frontend consumes Sol
Core. Turning on the JIT for a string comparison and a constructor allocation
per rule would leave the numerical loop hidden. Generate the worker and
collection operation in Core before compiling bytecode, and retain that
Core for the JIT.

## First change — share dispatch

Build separate indexes for equations and root transitions after imports
expand. Intern symbols per model and keep names for rendering and diagnostics.
Index by symbol and arity, then discriminate on fixed child tags where
several candidates share a root. Include variable patterns in every
applicable bucket. Merge candidates by original rule ID in source order.

For [shop.srs](../examples/srs/shop.srs), inspect the cart once to select
the empty or nonempty branch. In [retry.srs](../examples/srs/retry.srs),
the nonempty branch must return both purchase and retry. Keep repeated
variable comparisons structural even when the outer tags agree.

1. Start with an index in the VM path and keep the reference scan intact.
2. Generate one Core decision tree per busy bucket. Share projections and
   return ordered matches with their rule IDs in one VM call.
3. Measure conversions. If they dominate, keep values in the VM across
   deterministic steps and materialize terms at observation, replay and
   diagnostic boundaries. Keep a way to resume from the last committed step.

Equation dispatch must still detect a second match and report the same
ambiguity. Transitions preserve duplicate destinations. Even deterministic
`run` currently normalizes every enabled result before choosing one.
Skipping an unchosen branch could hide a failure there. Fuse steps only
when uniqueness is established or the implementation preserves that work.

## First numerical experiment — countdown timers

Consider this proposed test fixture using ordinary list equations.

```text
import Nat.

[] decay = [].
(X::Xs) decay = ((X - 1)::(Xs decay)).

Timers tick --> (Timers decay) tick. [advance]
init = [3 0 1] tick.
```

One step produces `[2 0 0] tick`. The next produces `[1 0 0] tick`.
The all-zero state still has an enabled self-loop. Stopping when the
buffer stops changing would change this model.

Recognize the empty and cons cases as a map only after establishing that
the list spine is preserved, each output depends only on its input element,
and no other equation can intercept a reachable intermediate term.
Resolve the imported Nat equations by definition. A symbol spelling alone
cannot justify arithmetic specialization.

| Stage | Representation of one tick |
| --- | --- |
| Reference | Reduce the recursive list equations and Peano subtraction. |
| Sol bytecode | Apply a generated top-level worker with a supported list map. |
| Sol JIT | Run the same eligible map over checked machine integers, using a vector only if packing pays. |

The worker returns zero for zero and subtracts one otherwise. Validate
the Nat shape and range at entry. Keep the packed representation across
ticks while those invariants hold. Preserve the ability to reconstruct
the exact list and numeral terms. If the JIT declines, run the equivalent
bytecode. If a representation guard fails, resume generic rewriting from
the original input to that step. Commit output, counters and random state
once, after success.

**Resource limits are observable.** Sol fuel and SRS normalization work
measure different things. Derive the reference node visits and equation
charges for this specific map, including the list and numeral traversal.
Use the fast path only when a conservative bound proves the whole
normalization fits and exact charges are available wherever exposed.
Near a limit, run the original step to preserve the first failing site
and the distinction between invalid and inconclusive. Never silently
increase the budget to admit a kernel.

## When to specialize

Collect counters for candidate rules, VM entries, conversions, allocations,
kernel invocations, JIT declines and time spent packing. Keep a short run
on bytecode. For a repeatedly observed eligible shape, estimate whether

```text
remaining calls × (bytecode time per call − native time per call)
    > compilation + packing + eventual unpacking
```

Use measured times including guards and recurring conversions. A step
cap is only an upper bound on remaining work. Start with per-process reuse.
Consider persistent bytecode caching after measuring cold starts. Key it
by normalized rules in import order, imported definitions, lowering and VM
versions, semantic options and any specialized constants. Include target
and CPU features for native artifacts. Recheck guards on reuse.

## Later experiments

| Technique | First useful case | Constraint |
| --- | --- | --- |
| Hash-consing and memoization | Repeated immutable subtrees and repeated observations | Bound retained memory, compare on hash collisions and preserve charges for duplicated subtrees. |
| Incremental matching | Few changed entities in a large world | Invalidate every match affected by changed fields and test against a full rescan. |
| Associative and commutative matching | Entity bags with fixed keys and a remainder | Introduce explicit multiset semantics separately. Existing lists and mailboxes retain order. Preserve counts and define how matches affect sampling. |
| Equality saturation with [egg](https://docs.rs/egg/latest/egg/tutorials/_01_background/index.html) | Optimize a pure arithmetic worker once before lowering | Use proven identities for its numeric domain, cap time and graph size, and extract by measured Sol cost. Keep observable transitions out of the e-graph. |
| Parallel execution | Independent simulations, then disjoint map chunks | Give each run its own seed and counters. Read one snapshot, retain output order and reproduce failures in reference order. |

For example, `(X - 1) + 1 = X` fails at zero under saturating subtraction.
Even a familiar algebraic rewrite needs the right domain. Parallelizing
two competing transitions can also remove an observable intermediate
state. Keep exhaustive graph construction on the established path until
the full ordered successor relation agrees.

## Evidence before enabling each change

Use the [SRS guide](2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md) as the
contract. Extend `test:SRS` and `test:SRSVerify` with the following checks.

- Compare the reference scan, existing VM, optimized bytecode and eligible
  native execution on generated bounded models. Check normal forms,
  observations, ordered rule IDs, labels, multiplicity and destination terms.
  Include hand-derived expected graphs to catch shared driver mistakes.
- Replay seeded traces in both directions. Cover overlapping transitions,
  repeated variables, ambiguous equations, duplicate edges, malformed
  lists, zero timers, declined kernels and an unchosen failing successor.
- Sweep work, reduction and step limits just below, at and above each
  boundary. Compare verdicts and failure sites. Confirm that retries
  consume no extra random draws and commit no partial output.
- Benchmark cold checkout, many rules sharing a prefix, sparse updates
  and timer batches over increasing lengths and tick counts. Record the
  model, seed, explicit limits, revision, architecture and JIT settings.
  Report startup, first tick, steady-state ticks per second, peak memory,
  allocation and the first run length where specialization pays back.
  Confirm native execution with counters and report declines separately.

Ship dispatch independently if it improves end-to-end time on rule-heavy
models without a material cold-start regression. Enable a numerical fast
path only for measured winning cases with matching traces and limits.
Keep `--engine ref` available for diagnosis. All measurements above are
proposed work.
