# Measure checker: a function used as a value (29 November 2026)

Kind: delivery record. Branch `fix/measure-partial-application`.

## The hole

The termination checker (`measureErrs` in `compiler/Safety.hs`) collected only
saturated calls to functions in the recursive group. A measured function that
referred to itself unapplied or partially applied passed with no obligation:

```
apply g t = g t.
loop : (t : T | measure t) -> Int.
loop t = apply loop t.
```

`fpr check` said "1 file ok" for a function that never terminates. Found by the
preconditions sweep (2026-11-29-PRECONDITIONS-SWEEP.md), which left
`json.equalGo` unsafe rather than rely on it.

## The fix

`mcollect` now also records a reference to a group function that has fewer
arguments than its arity, and `callErr` refuses it first:

    loop (clause 1): loop is used as a value (0 of 1 arguments), so it can be
    called with any arguments and the measure cannot be verified -- call it
    directly with all its arguments

The function then falls back to needing an `unsafe` signature, as any
unverified recursion does. Conformance case: `tests/conformance/measure-escaping-self`.

Wrapping the function in a lambda (`apply (fn x -> loop x) t`) was already
sound: the checker walks into the lambda and checks `loop x` as a call, and `x`
is not smaller than `t`, so it is refused.
