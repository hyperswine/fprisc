# Sol Rewriting System (SRS)

**Proposal and first implementation · 20 December 2026**

Write a model as a set of rewrite rules, run it on the Sol bytecode VM,
then ask whether every execution satisfies a property. The first useful
milestone is a checkout model where simulation can succeed and verification
can still find a way for the customer to wait forever.

The `.srs` frontend ships in `fpr`. Simulation and replay need no external
checker. Build the [optional Spot adapter](../tools/srs/README.md) for LTL.

```sh
make srs
./fpr srs run examples/srs/shop.srs
./srs trace examples/srs/retry.srs --seed 7 > /tmp/retry.trace
./srs replay examples/srs/retry.srs /tmp/retry.trace --engine vm
make srs-spot
./srs check examples/srs/shop.srs
./srs check examples/srs/retry.srs
```

The last command exits with status 1 because retry can run forever.

## Implementation stages

| Stage | Deliverable | Acceptance |
| --- | --- | --- |
| 1 | Frontend | Parse located terms, rules and LTL. Expand imports and Nat. Reject invalid bindings, cycles and duplicate labels. |
| 2 | Reference semantics | Normalize inside out with bounded reductions. Preserve all enabled root transitions in source order. |
| 3 | Simulation | Run deterministically, sample by seed and replay a saved trace against the model. |
| 4 | Sol bytecode | Compile matching and substitution to the existing VM. Compare normal forms, observations and labeled edges on generated terms. |
| 5 | Spot | Explore complete explicit graphs and check negated LTL with an optional out-of-process Spot helper. |
| 6 | Evidence and limits | Validate every counterexample against the model and the formula. Distinguish invalid models, truncated checks and actual violations. |
| 7 | Qualification | Cross-check small graphs with Maude, exercise both build configurations in CI and document packaging. |

The [implementation](../sol-vm/SRS/) uses Spot as the primary LTL
engine. A separate executable keeps the ordinary compiler independent of
the C++ library and lets the command deadline cover verification too.

## A checkout in five clauses

```text
import Nat.

(Id Price) Bal buy = Bal - Price.

(Item::Items) Bal purchase --> Items (Item Bal buy) purchase. [purchase]
[]            Bal purchase --> Bal done.                     [complete]

init = [(apple 3) (milk 5)] 20 purchase.
```

Keep the state first and append the event. This is a convention. The
matcher sees ordered terms, so the model can choose another layout.
A period ends a clause, an optional label names a step and `#` starts a
line comment. Uppercase names in patterns bind variables. Lowercase names
are symbols. Parentheses group a term of fixed arity. A list such as
`[a b]` expands to `a::(b::[])`.

The built-in `Nat` module defines subtraction entirely with equations.
Numerals abbreviate repeated applications of `s` to `z`.

```text
X    - z    = X.
s(X) - s(Y) = X - Y.
z    - s(Y) = z.
```

The observable trace is short even if subtraction takes many reductions.

| Step | Rule | Normalized state |
| --- | --- | --- |
| 0 | Initial | `[(apple 3) (milk 5)] 20 purchase` |
| 1 | purchase | `[(milk 5)] 17 purchase` |
| 2 | purchase | `[] 12 purchase` |
| 3 | complete | `12 done` |

Subtraction saturates at zero. With a balance of 2 the model would still
remove the apple. A nonnegative balance invariant would miss that bug.
To model a real payment, check affordability before removing the item and
give insufficient funds an explicit outcome.

## More examples

| Model | Shows |
| --- | --- |
| [light.srs](../examples/srs/light.srs) | Every temporal operator on a three-state cycle. Two properties are false on purpose. |
| [mutex.srs](../examples/srs/mutex.srs) | Mutual exclusion holds. Without fairness one process can starve. |
| [river.srs](../examples/srs/river.srs) | Repeated variables in patterns. The counterexample to "no safe solution exists" is the solution. |
| [dining.srs](../examples/srs/dining.srs) | A deadlock, shown as a terminal stutter. |
| [queue.srs](../examples/srs/queue.srs) | Lists, a recursive length and Nat equality. |
| [gcd.srs](../examples/srs/gcd.srs) | Equations only. `srs run` prints `6`. |

[bool.srs](../examples/srs/bool.srs) holds the `not`, `and` and `or`
tables these models import. Observation equations may not overlap, so a
default case is written as a computed Boolean.

## Parsing and imports

`import "shop.srs".` resolves relative to the importing file. A bare
`import shop.` adds the `.srs` extension. Imports expand in source order,
once per canonical path. The expanded model needs exactly one `init`.
Put a label after the period on the same line as the rule or check. Start
the next clause on a new line when it begins with a single-item list.

Cons (`::`) binds more tightly than juxtaposition and associates to the
right. Substituting a sequence for a variable preserves its grouping.
Group a multi-symbol list item in parentheses. `z` denotes zero and
`s(X)` denotes successor. A numeric literal is limited to 4096 because
the representation is unary. Subtraction requires `import Nat.`

## What counts as one step?

1. Expand imports and syntax sugar. Reject import cycles, unbound variables
   on the right, duplicate labels and a non-ground initial state.
2. Normalize the initial term with `=`. Reduce children left to right
   before their parent and repeat after substitution. Require a unique
   matching equation at each redex. Report ambiguity as a model error.
3. Match **every** enabled `-->` rule against the whole normalized state.
   Repeated variables require structural equality. Substitute the bindings
   into each result and normalize it before exposing the successor.
4. Retain the rule and source location on each edge, even when two rules
   produce the same state. Intern equal states once and compare full terms
   in an ordered map.

Transitions match only at the root. Equations can
reduce inside `(Item Bal buy)` while the next purchase waits. An actor
model can expose scheduling choices with separate rules on the whole
system. Arbitrary nested transitions would introduce additional interleavings
and need a separate design decision.

A model may loop through transitions intentionally. An equation that
exhausts its reduction budget prevents us from determining the next state.
Stop with a diagnostic and an inconclusive check. Never turn that limit
into a terminal state.

## A property that distinguishes simulation from verification

Add two observations and a property to the checkout model. In a property,
a bare predicate name applies to the current normalized state. Observations
must reduce to a Boolean on every reachable state where evaluated.

```text
Items Bal purchase finished = false.
Bal done           finished = true.

check eventually finished. [termination]
```

Each purchase shortens the list and completion reaches `done`. Now add
a retry that can defer any nonempty checkout.

```text
(Item::Items) Bal purchase --> (Item::Items) Bal purchase. [retry]
```

A runner choosing the first rule still prints `12 done`. One possible counterexample
is an immediate retry. The checker can also find a loop after a purchase.

```text
VIOLATED termination
  0  [(apple 3) (milk 5)] 20 purchase
  1  [(apple 3) (milk 5)] 20 purchase   [retry]
     repeat from step 0
```

This one-edge loop suffices to refute the property. SRS assumes no
scheduler fairness. A retry cap could make progress explicit in the model.

Use ordinary linear temporal logic (LTL) over all paths from `init`.
Support Boolean connectives and `always`, `eventually`, `next` and
`until`. Observe the initial state and each completed transition.
For LTL only, repeat a terminal state forever. Preserve its original
zero out-degree for deadlock diagnostics. A stuck checkout therefore
fails the property even though it has no further steps.

From highest to lowest precedence the property operators are unary
`not`, `next`, `always` and `eventually`, then `until`, `and`, `or` and
`->`. Binary operators associate to the right. `until` requires its
right operand to become true. Constants `true` and `false` need no
observation equations. An observation on a sequence appends its name
as one more field before normalization.

## One execution interface

[Engine.hs](../sol-vm/SRS/Engine.hs) supplies the same `initialState`,
`successors` and `observe` operations to every command. The default
`--engine ref` uses the reference matcher over immutable terms. `--engine vm`
lowers each equation and transition to its own closed Sol function via
[Bytecode.hs](../sol-vm/SRS/Bytecode.hs). The existing VM executes matching,
structural equality and substitution. The host walks terms, enforces
budgets and calls every applicable rule. Keeping the scheduler outside
the generated code preserves all choices. Both give the same answers. The
VM converts a term for every call, so it is slower. It was the default
[until 29 December](2026-12-29-SRS-INCREMENTAL-STEPS.md).

Before calling an engine, the host compares the symbol and arity of a
rule's root and of its direct children with the term. A rule that fails
this index cannot match and is skipped. Everything deeper, and every
repeated variable, is still decided by the engine. After an equation or a
transition fires, only the nodes its right side builds are normalized again,
and an observation examines only the name it appends. A part bound to a
variable is already normal, so `4096 - 4096` fits the default budgets and a
step costs what its rules write, not what the state holds.

| Command | Behavior |
| --- | --- |
| `srs run MODEL` | Select the first edge until terminal and print the final state. |
| `srs trace MODEL --seed 7` | Sample edges with SplitMix64, recording the seed, cap, rule IDs, labels and states. The default seed is 0. |
| `srs replay MODEL TRACE` | Recompute the recorded sample and compare every line. The recorded cap must fit the current limit. |
| `srs check MODEL` | Explore all reachable states and check every property. Print a replayed witness for each violation. |

Use `fpr srs` directly or `make srs` for the alias. A trace ending in
`sample limit` is a bounded sample. A run that exhausts its step budget
is inconclusive. The checker has no simulation step limit.

| Option | Default | Scope |
| --- | ---: | --- |
| `--steps` | 1,000 | Transitions per run or trace, maximum recorded cap for replay |
| `--states` | 10,000 | Distinct reachable terms in a check |
| `--reductions` | 10,000 | Successful equations per normalization |
| `--work` | 200,000 | Term nodes visited per normalization, including substitutions |
| `--timeout-ms` | 10,000 | Model loading, execution and verification together |

Exit status 0 means command success or all properties verified. Status 1
means a validated violation, 2 means invalid input and 3 means inconclusive.
A check prints one verdict per property. An inconclusive property prints
`INCONCLUSIVE name: reason` and the others keep their verdicts. The status
is 1 if any property is violated, otherwise 3 if any is inconclusive.
A verified result depends on the chosen checker and the explored model.
A sampled run or an incomplete graph cannot establish a property.

## LTL checking with Spot

1. [Graph.hs](../sol-vm/SRS/Graph.hs) explores the reachable graph in
   breadth-first order and assigns dense IDs. It evaluates every required
   observation at every state.
2. [Spot.hs](../sol-vm/SRS/Spot.hs) sends the graph, bit vectors and a
   formula over numbered propositions to `srs-spot`. The [protocol and build
   guide](../tools/srs/README.md) covers discovery, limits and distribution.
3. The helper constructs an [explicit Kripke graph](https://spot.lre.epita.fr/tut52.html)
   and translates the negated property using the same proposition dictionary.
   Spot checks for an accepting run and returns a prefix and repeating
   cycle of state IDs if one exists.
4. The host replays every edge, including the loop closure, with the
   reference interpreter. It recovers the first matching source label
   for parallel edges and independently evaluates the original formula
   on that path. Strong until uses a least fixed point. A false witness,
   truncated reply or failed checker makes the result inconclusive.

### Independent cross-check

[The verification suite](../tests/SRSVerify.hs) specifies the expected
graphs separately for checkout, retry, a stuck state and parallel edges.
It compares the actual labeled edges and observations against those
specifications. Maude checks six separately written LTL properties per
graph. Spot checks the same 24 verdicts plus constant and multi-predicate
cases. Maude is a test oracle for finite examples. A general translation
of arbitrary user equations would also need to preserve the exact
normalization order and root-only transitions.

## Acceptance tests and scope

- [Compare the interpreter and Sol VM](../tests/SRS.hs) on 512 generated small ground terms.
  Check normal forms, complete labeled successor sets and observations.
- [Compare both with an independent engine](../tests/SRSDifferential.hs) on 1,500
  generated models and every model in `examples/srs` and `models`. The two
  matchers share one driver, so comparing them cannot show a fault in it.
- Check the four checkout states above, the empty cart and underpayment.
  Add retry, replay its cycle and verify that removing retry restores progress.
- Test a terminal unfinished state, two labels with the same destination,
  a missing observation, a divergent equation and a state limit of one.
  None of these should silently discard a possible execution.
- Require one working LTL backend for the first verification release.
  Defer a second backend, custom Büchi construction, fairness extensions,
  partial-order reduction and symbolic exploration until models need them.
