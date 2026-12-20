# Sol Rewriting System (SRS)

**Proposal · 20 December 2026**

Write a model as a set of rewrite rules, run it on the Sol bytecode VM,
then ask whether every execution satisfies a property. The first useful
milestone is a checkout model where simulation can succeed and verification
can still find a way for the customer to wait forever.

SRS would have its own `.srs` frontend. The syntax, commands and interfaces
below are proposed. Ordinary simulation should work in process without
installing a model checker.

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

The proposed `Nat` module can define subtraction entirely with equations.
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
   on hash collisions.

Root-only transitions are a proposed first restriction. Equations can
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

A runner choosing the first rule still prints `12 done`. The checker
should report the following possible execution.

```text
FAIL termination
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

## One execution interface

```haskell
data Model s = Model
  { initial    :: s
  , successors :: s -> Either ModelError [(RuleId, s)]
  , observe    :: s -> Predicate -> Either ModelError Bool
  }
```

Start with a small reference interpreter over immutable terms. Lower the
same patterns, substitutions and equation reductions to Sol bytecode
under `compiler/`. Compile matches so the caller can enumerate all enabled
rules. Committing to the first successful match inside the VM would lose
the retry counterexample. Keep I/O, randomness and scheduling policy in
the driver so a state determines its successors.

| Proposed command | Behavior |
| --- | --- |
| `srs run shop.srs` | Choose the first enabled rule in source order and print the result. |
| `srs trace shop.srs --seed 7` | Sample enabled edges and record the seed, rule IDs and states for replay. |
| `srs check shop.srs` | Check each property and print a counterexample when one exists. |

## Native LTL checking from Haskell

Prototype [Spot](https://spot.lre.epita.fr/) as an optional verifier.
Start with its [explicit Kripke graph](https://spot.lre.epita.fr/tut52.html)
so the first integration needs no callbacks into Haskell.

1. Explore reachable states in Haskell. Assign dense IDs and retain the
   mapping back to terms and labeled edges. Evaluate each atomic predicate
   into a bit vector per state, with a shared table of proposition names.
2. Pass the initial ID, adjacency arrays, predicate bits and formula to
   a small C++ wrapper through an `extern "C"` ABI. Keep C++ objects
   private, catch exceptions at the boundary and provide a result destructor.
   Use a safe Haskell FFI call and bracket the result lifetime.
3. Build the graph and translate the **negated** property with the same
   proposition dictionary. Ask Spot for an intersecting accepting run.
   Project it onto model IDs and return a finite prefix and a repeating
   cycle. Recover a matching rule for each edge and replay it in SRS.
4. Return **verified** only after a complete check, **violated** for a
   validated counterexample and **inconclusive** for resource limits,
   missing backend or backend failure. Report malformed models separately.
   Verification covers the supplied model and initial state. A sampled
   run or truncated graph cannot establish the property.

If graph storage dominates, try Spot's [on-demand successor interface](https://spot.lre.epita.fr/tut51.html).
Measure callback overhead and memory before adopting it. Review Spot's
license and packaging against the repository's [MIT license](../LICENSE)
before distributing a linked checker. Keep the normal Sol build independent.

### Alternative backend and cross-check

A [Maude LTL](https://maude.cs.illinois.edu/manual/maude-manualch12.html)
exporter could provide the first verifier if native packaging is awkward.
Wrap the state in a dedicated constructor so transition rules match only
at the root. Translate predicates to satisfaction equations and preserve
rule labels. Use direct Maude equations only for a supported terminating,
confluent subset coherent with the rules. Reject unsupported translations
or encode the SRS evaluation order explicitly. Comparing successor sets
on small models catches translation errors that a shared verdict can hide.

## Acceptance tests and scope

- Compare the interpreter and Sol VM on generated small ground terms.
  Check normal forms, complete labeled successor sets and observations.
- Check the four checkout states above, the empty cart and underpayment.
  Add retry, replay its cycle and verify that removing retry restores progress.
- Test a terminal unfinished state, two labels with the same destination,
  a missing observation, a divergent equation and a state limit of one.
  None of these should silently discard a possible execution.
- Require one working LTL backend for the first verification release.
  Defer a second backend, custom Büchi construction, fairness extensions,
  partial-order reduction and symbolic exploration until models need them.
