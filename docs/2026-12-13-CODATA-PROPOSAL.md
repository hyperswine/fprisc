# Codata and productivity checking

Draft proposal, 13 December 2026. Applies to FP-RISC at `a6a88489`
(0.24.0-dev). All examples using `CoType`, `Inf`, `delay` or `force` describe
proposed syntax. No language change has shipped with this page.

## Decision requested

Add `CoType` for declarations and `Inf a` for suspended computations.
Keep evaluation strict everywhere else. Let a verified productive definition
satisfy the recursion check without an `unsafe` signature. Consumers that
recurse over a finite budget keep their existing `measure` proofs.

Today we can write the following with ordinary closures.

```haskell
Stream = Type (CoCons Int (Unit -> Stream)).
from : unsafe Int -> Stream .
from n = CoCons n (fn u -> from (n + 1)).
```

Both 0.19.0 and the local 0.24.0-dev compiler ran a consumer that took
five elements starting at 1. Both rejected the producer without `unsafe`.
The missing distinction is between a call that recurses before returning
anything and a call that returns one observable step with more work suspended.

## One step at a time

```haskell
Stream a = CoType (CoCons a (Inf (Stream a))).
CoList a = CoType (CoNil | CoListCons a (Inf (CoList a))).

naturals : Int -> Stream Int .
naturals n = CoCons n (delay (naturals (n + 1))).

mapStream : (a -> b) -> Stream a -> Stream b .
mapStream f s = case s of
  CoCons x xs -> CoCons (f x) (delay (mapStream f (force xs))).

take : (n : Int | measure n) -> Stream a -> List a .
take n s =
  if n <= 0 then Nil
  else case s of
    CoCons x xs ->
      x :: (if n == 1 then Nil else take (n - 1) (force xs)).

main = print (take 3 (naturals 10)).
```

Expected output is `[10, 11, 12]`. Strict argument evaluation constructs
the first cell before entering `take`. The consumer forces exactly two
tails. The `n == 1` branch avoids constructing a fourth cell. Even
`take 0 (naturals 10)` constructs the initial cell. A consumer that must
avoid all work at zero can take an `Inf (Stream a)` as its input.

Each observation of a `Stream` yields a cell. A `CoList` can also report
`CoNil`. Ending a conversation is a valid observation.

## A server as a value

A server's next state depends on the request. Put the delayed continuation
in the result of a handler so a client can choose the next request after
seeing the previous reply.

```haskell
Request = Type (Get | Increment | Reset).
Server req res = CoType (Await (req -> (res, Inf (Server req res)))).

counter : Int -> Server Request Int .
counter n =
  Await (fn request ->
    next = case request of
        Get -> n
      | Increment -> n + 1
      | Reset -> 0;
    (next, delay (counter next))).

serveRequests : Server req res -> CoList req -> CoList res .
serveRequests server requests = case requests of
    CoNil -> CoNil
  | CoListCons request rest ->
      case server of
        Await handle ->
          (reply, next) = handle request;
          CoListCons reply (delay (serveRequests (force next) (force rest))).

client : Unit -> CoList Request .
client u = CoListCons Increment (delay (CoListCons Get (delay (client Unit)))).
```

Reading six replies from `serveRequests (counter 0) (client Unit)` should
give `[1, 1, 2, 2, 3, 3]`. An empty client invokes no handler. The server
holds ordinary immutable state. A driver chooses when to advance it.
Mailbox delivery, scheduling, socket ownership and timeouts stay with the
driver. The proof gives no guarantee that a request will arrive.

## Types and evaluation

- Parse `CoType` in the declaration position occupied by `Type`. Reuse
  constructor application, pattern matching and exhaustiveness checks.
  Keep `Type` declarations and existing closure programs compatible.
- In the first release, allow regular self references only, with the same
  parameters under `Inf`. Permit tuples and function results along that
  path. Reject recursive occurrences in function arguments, strict fields
  and unknown type wrappers. Check resolved types across module boundaries.
  Defer mutually recursive type declarations.
- `delay e` has type `Inf a` when `e` has type `a`. It captures its environment
  without evaluating `e`. It must be a special form in a strict language.
  `force t` requires `t : Inf a` and evaluates its body to an `a`. Matching
  a constructor never forces an `Inf` field. No implicit conversions.
- Use call by name initially. Two forces run the body twice, including any
  effects. Preserve evaluation order and multiplicity during optimisation.
  Defer memoisation and one-shot suspensions. Reject unrestricted delays
  that capture linear resources, including through aggregates or closures.
  Apply the same rule to stored handlers. Unsupported ownership cases must
  fail closed even in an `unsafe` definition.
- Preserve the distinction between `Inf a` and `Unit -> a` through checking.
  Afterwards lower `delay e` to a closure with a fresh ignored parameter
  and `force t` to application to `Unit`. Reuse existing closure restrictions
  in each target profile. Keep the forms contextual and test existing names
  and record fields such as `delay` before reserving any spelling.

## What counts as progress

Under the usual assumptions that inputs are productive and external
operations and callbacks return, each demanded step must expose a constructor
in finite work. For an `Await` handler, each application must also return a
reply and suspended continuation in finite work. The checker proves guarded
recursion within the definition. It cannot establish that arbitrary I/O,
callbacks or unsafe code will return.

Start with a conservative proof over resolved names and constructor fields.

1. Use the existing call graph to find strongly connected components (SCCs).
   For a candidate group, require explicit signatures returning a known
   `CoType`. Check all members together. Retain the existing measure path
   for finite recursion. Defer mixed proofs within one SCC.
2. Walk each result path through branches, cases and final block expressions.
   Check strict bindings, conditions, scrutinees and ordinary arguments for
   unguarded references. Recognise a guard only when a returned constructor
   stores a syntactic `delay` in its declared recursive field. Track nested
   returned constructors for the two-cell client. For servers, follow the
   declared handler result through the returned tuple to the delayed field.
3. Initially require every reference to a group member to be a saturated
   call in the result position of such a suspended continuation. Check its
   arguments separately. Reject escaping references, partial applications
   and unrecognised helpers. A recursive call consumed by a projection,
   case, immediate force or another function earns no credit. Forcing an
   independent input tail as in `mapStream` is allowed.
4. Reject the whole proof if any path fails. Report the call site, the
   enclosing field and the reason. Keep the existing explicit `unsafe`
   fallback for unproved recursion. Ill-typed uses remain errors.
5. Later, permit direct unguarded forwarding calls between members when
   removing all proven guarded edges leaves an acyclic graph. A single
   guarded edge somewhere in a group is insufficient.

For example, the following definition passes a superficial test for a
recursive call underneath `delay`. Its second cell never arrives.

```haskell
bad : Int -> Stream Int .
bad n = CoCons n (delay (skip (bad n))).

skip : Stream Int -> Stream Int .
skip s = case s of CoCons x xs -> force xs.
```

Forcing the tail asks `skip` to force the same computation again. The
result-position rule refuses the recursive argument to `skip`. Likewise,
`force (delay (bad n))` alone returns no constructor. A stream filter that
recurses immediately when its predicate fails may search forever. Offer a
stream of optional results when callers need one observation per input.

## Compiler integration

- Extend [the parser](../compiler/Frontend/Parser.hs) and surface syntax.
  Preserve declaration kind, resolved field paths and suspension sites
  through module expansion, inference and [linearity](../compiler/Frontend/Linearity.hs).
  Keep delay boundaries intact during rewrites and guard insertion.
- Add a shared productivity pass beside [Safety](../compiler/Safety.hs).
  Feed it resolved type and constructor information. In `checkSafety`,
  subtract both measured and productive names from `recursive0` before
  adding local recursion obligations. Preserve measure errors, unsafe
  callee propagation (including delayed calls), trust rules and preconditions.
  A productive producer can still require an unsafe signature for other reasons.
- Use the same decision in [native compilation](../compiler/Compile.hs)
  and [Sol](../sol-vm/Sol/Main.hs). Include the new syntax and proof rules
  in cache invalidation. Audit tools that call `measureCheck` directly.
- Keep productive groups out of `safetyMeasures`. [WCET](2026-12-12-FPR-WCET.md)
  and region analysis need independent finite bounds for observations and
  work per observation. Report unknown when either is missing. Productivity
  alone says nothing about retained memory or a deadline.

## Delivery and acceptance

| Phase | Scope | Evidence required on native and Sol |
| --- | --- | --- |
| P1 | Explicit suspensions and closure lowering | Unforced effects stay dormant, forcing twice runs twice, wrong types and linear captures fail |
| P2 | Coinductive declarations and direct guarded producers | Naturals and map pass without `unsafe`, strict self fields and negative occurrences fail, taking three forces two tails |
| P3 | Handler results and guarded mutual functions | Counter and infinite client give six expected replies, reset works, empty input invokes no handler, guarded even/odd passes |
| P4 | Library and diagnostics | Add a dedicated codata module, keep [byte streams](../std/stream.fpr) separate, document rejection sites and migration |

Before enabling safe corecursion, add refusal tests for a strict recursive
binding, immediate force, the `skip` example, a hidden higher-order call,
an unguarded branch and an SCC containing an unguarded subcycle. Exercise
imported constructors and delayed unsafe callees. Run existing measure,
ownership, profile and cost suites unchanged. Keep each rejected program
as a regression test even if a later checker accepts more productive forms.
