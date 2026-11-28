# Preconditions sweep: run-time checks and `unsafe` list walks in std (29 November 2026)

Kind: delivery record. Branch `refactor/preconditions` in fprisc, from main 1add7972.
Not merged. qos is not touched (its modules are hash-pinned).

The aim: where std returned an `Err` for an argument a caller can get wrong, or marked a
plain structural walk `unsafe`, say it in the signature instead. A precondition is proved
at the call site when the caller's own preconditions, guards, `case`/`if` or literal
binds give it. Otherwise the compiler inserts a run-time check that names the caller. A
`measure` proves termination, so the function leaves the unsafe set.

## What moved

**Preconditions (an `Err` became a precondition).**

| Function | Was | Now |
|---|---|---|
| `std/gpio` `input` | `Err "pull is 0 (none), 1 (up) or 2 (down)"` | `(pull : Int \| pull >= 0 and pull <= 2)` |
| `std/transport` `open` | `Err (Invalid "chunk limit must be positive")` | `(chunk : Int \| chunk > 0)` |
| `std/ownedtransport` `open` | passed `T.open`'s `Err` on as `OpenFailed` | same precondition, so a check names its caller |

No caller in fprisc passes `Gpio.input` a pull. Every `Transport.open` caller passes a
literal, or a chunk that `connectWith`/`adoptWith` have already rejected with the same
`Invalid` when it was not positive. `tls` passes `min chunk 16384` taken from an open
connection. `connect`, `adopt` and `connectWith` still return the `Invalid` `Err`, so
socket users see no change. `fpr check` now refuses `T.open 0 ...` at compile time:
"requires (chunk > 0, given 0), which is false here".

**Measures (`unsafe` became `measure`).**

- `std/json`: `fromWireGo`, `wiresGo` and `fieldsGo` have structural measures. A `WList`,
  `WRec` or `WCon` holds its children directly, so `Json.fromWire` is now safe.
- `std/live`: `rev`, `has`, `without`, `elements`, `putAll`, `dropAll`, `pushAll` and
  `stampsGo` have structural measures over their list argument. The patch helpers
  `inserted`, `rawLength`, `common` and `delta` are also structural. `splicesGo` is
  measured by its splice budget. `diagonal` uses `measure (sum - i)`, with the floor
  given by its `i > sum` guard. `resync` uses `measure (most - sum)`.
  - `common` and `diffKeyed` matched on a tuple, `case (a, b) of`. The measure checker
    sees a pattern variable as a subterm only when the scrutinee is the measured variable
    itself. So both now use nested `case`s, with the same arms in the same order.
  - `resync` compared against `2 * resyncWindow`. A measure can name only parameters, so
    the bound is now a parameter, `most`, which `splicesGo` passes as `2 * resyncWindow`.
  - `appendW` is gone. `withArgs` and `withLast` call `List.append`.

  `withArgs`, `withLast`, `push`, `splice`, `splices`, `structural`, `stamps` and
  `handle` no longer call anything unsafe. A standalone `fpr check` of std/live (with
  `serve` renamed, see below) reports 19 safety findings instead of 27.

## Skipped, and why

- **`std/actor` `deadlineAfter` (`ms < 0`).** `tests/base/deadlines.fpr` checks that
  `callWithin (0 - 1) ...` returns `Err "invalid deadline duration"`, so the `Err` is
  public behaviour of `callWithin`. `deadlineAfter` has no signature, and its callers
  include `std/mvu`, which passes `cfg.serviceMs`. A record field cannot carry a fact,
  so that call would become a run-time check, and a negative `serviceMs` would stop the
  actor instead of taking the `Err` path. The overflow half (`ms > maxMs - now`) depends
  on the clock and has to stay an `Err` anyway.
- **`std/json` `equalGo`/`allEq`, `emit*`, `toWireGo`/`valuesGo`/`pairsGo`.** In each
  one, the `Object` arm reaches its children through `M.entries m` or
  `M.equalBy equalGo`. The result of a call is not a structural subterm, so no measure
  verifies. The only structural route is to walk std/map's `Tree` constructors from
  json, which would tie json to map's representation. Left `unsafe`.
- **`std/json` parser (`value`, `items`, `members`, ...).** These recurse on a string
  index. A measure needs `strlen s - i`, and predicates have no `strlen`/`len` atom.
- **`std/live` `eachSnap`, `wholeSnap`, the actor loops and `ticker`/`watcher`.** These
  recurse through closures or run forever by design.

## Blocked on missing `len`/`strlen` atoms

Predicates have no length atom and cannot constrain record fields. So no index-bounds
precondition can be written, for example for json's string parser, `quoteGo`, or
std/live's `L.drop i o` lookups. The same gap means that a
measure over a string position (`strlen s - i`) cannot be stated. Every string-index
walk in std stays `unsafe` until predicates get a length atom.

## Found: a measure is "proved" through a higher-order self-reference

The measure checker collects only saturated calls. A function passed as a value to
another function is not collected. So this is accepted as terminating:

```
apply : (T -> Int) -> T -> Int .
apply g t = g t.
loop : (t : T | measure t) -> Int .
loop t = apply loop t.
```

`fpr check` says "1 file ok". `loop` never terminates. `json.equalGo` would pass the
same way, through `M.equalBy equalGo`, so this sweep does not give it a measure. The
fix belongs in `compiler/Safety.hs` (`mcollect`): an unsaturated reference to a member
of the measured group should be refused, or should count as a call it cannot verify.
Not changed here.

## Checks

`tests/std/preconditions.fpr` (golden) opens a transport with a literal chunk and through
a caller's own precondition, and round-trips a nested `Wire` through `fromWire`/`toWire`.
`fpr check` on gpio, transport, ownedtransport and tls matches main apart from line
numbers. On json it drops `fromWire` from the standalone findings. On live it shows only
main's `serve` name-leak errors. `fpr stdcheck` passes on transport, ownedtransport, json
and tls. gpio and live fail with their listed known reasons.
