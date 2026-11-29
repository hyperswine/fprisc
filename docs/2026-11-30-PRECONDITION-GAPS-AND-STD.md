# Preconditions: three prover gaps and a first std batch (30 November 2026)

Kind: delivery record. Branch `precond/len-spellings` in fprisc, from main `8bf3d011`.
Follows the [`require`/aliases/widths record](2026-11-30-PRECONDITION-REQUIRE-ALIASES-WIDTHS.md).
A read-only search of fprisc, QOS and the app repos for code that could use the new
preconditions found two compiler gaps that blocked more candidates than any single site;
applying the first std candidates found a third.

## Gap 1: length functions

The prover knew only the spellings `listLen` and `strlen`, but code writes `List.len`
(128 uses across the repos), `L.length` (87), `List.length` (86), `Str.len` (62) and
`String.len`. A guard like `if List.len xs > 2` therefore proved nothing.

`Precond.lengthFunctions` now recognises, across the whole program, every function that
computes a length, from its definition: a one-parameter function whose body is `listLen`
or `strlen` (or another such function) applied to the parameter, directly or as a lambda
(the prelude's `List.len` and `Str.len`, std/string's `length`), and one that counts a
list from 0 with the accumulator loop std/list's `length` uses (`case xs of Nil -> n |
_ :: r -> go r (n + 1)`, called as `go xs 0`). The prover reads a call of any of them as
`len x`, in facts and in goals; the code still calls the function as written. A function
that is not exactly a length (`listLen xs + 1`) is not recognised. The table travels in
`PreInts` (now a record of the parameter domains and the length functions), built from
every unit like the precondition table.

## Gap 2: predicates naming later parameters

Index helpers usually take the index first (`u8 at s`, `slice from to s`), and a predicate
could only name an earlier parameter. It may now name any other parameter:

```
byteAt : (i : Int | i >= 0 and i < len s) -> (s : String) -> Int.
```

The parser rewrites the name to its position, as for earlier parameters. A saturated call
substitutes every argument. A partial application that has not supplied a named argument
(`byteAt 5`) cannot check that slot yet, so it goes through the checked entry, which now
also checks such deferred slots when the last argument arrives (`Precond.deferred`,
`entryNeeded`; `Compile.hs` uses the same rule for the shared entries of foreign
signatures).

## Gap 3: clause fall-through

`examples/pos1_core.fpr` writes

```
cash total tendered | total < 0 or tendered < 0 = InvalidCash.
cash total tendered | tendered < total = Short (difference total tendered).
cash total tendered = Change (difference tendered total).
```

Reaching the second clause means the first one's guard was false, but each clause was
analysed on its own. Now, when an earlier clause of the same function has only variable
patterns and a single Boolean guard, a later clause gets that guard's negation as facts:
`| a or b` gives `not a` and `not b`, a comparison gives its negation, renamed to the later
clause's pattern names by position. A guard list (`| a, b`, a conjunction) and a clause
with constructor patterns give nothing, since its failure does not say which part failed.

## The std batch

| Where | Was | Now |
|---|---|---|
| `examples/pos1_core.fpr` `difference` | `right >= 0`, comment "no cross-parameter refinement" | `right >= 0 and right <= left`; both `cash` calls proved (gap 3), and the `restock -> addStock` calls too |
| `examples/pos1_core.fpr` `boundedQuantity` | two `0..999` predicates | `Qty` alias |
| `std/parse` `hexN` | `Err "invalid hex width"` for `n < 0` | `(n : Int \| n >= 0)` |
| `std/crypto` `random` | `Err "entropy length must be 1..4096"` | `(count : Int \| count >= 1 and count <= 4096)` |
| `std/transport` `resolverCreate` | `Err (Invalid "resolver capacity must be positive")` | `(count : Int \| count >= 1)` |
| `std/mqtt` `decoder`, `create` | `Err "invalid MQTT decoder limits"` | preconditions on both limits; the `Result` stays so callers keep their shape |
| `std/browser` `console` | `if limit < 1 then error ...` | `require (limit >= 1) "..."` |
| `examples/tangnano20k_motor.fpr` | `if ... then error ... else Unit` | `require`, and `pairs` states `onMs >= 1`, `offMs >= 1` (proved) |
| `std/pagination` and `examples/lib/pagination` | `size > 0`, `count >= 0` twice | `PageSize`, `Count` aliases |
| `std/program` `exit`, `fail` | `0..255` twice | `ExitCode` alias |
| `std/math` `mod`/`quot`/`rem`, `std/geom` `lerpInt` | `!= 0` four times | `NonZero` alias (geom uses `M.NonZero`) |
| `examples/printer-dashboard/resourcecore.fpr` | `4..4194304` twice | `Frame` alias |

Every caller of the converted `Err` paths passes a literal or an already-checked value, and
no test matched the removed messages. The transport reads (`readSome`, `readExactly`,
`attemptRead`) were left as they are: most callers pass computed sizes, so the change would
add checks and turn a recoverable `Err` into a trap.

`fpr check` on the changed std files reports exactly the findings main reports for them
(standalone-check safety notes, and `std/math`'s `log` type error), only at shifted lines.

## Tests

- `tests/Preconditions.hs`: length functions (a wrapper, a lambda, a counting loop, and a
  near-miss that is not a length); a later parameter, its partial application and the
  deferred check in the checked entry; clause fall-through, and the guard-list and
  constructor-pattern cases that give nothing.
- `tests/conformance/precond-length-spellings` (the real `List.len`, std/list `length`,
  `Str.len`, std/string `length`) and `precond-later-parameter` (including the deferred
  check firing at saturation).

Results on `8bf3d011` plus this branch: the 51 unit-test suites pass; the push-tier Sol
checks run 39 (with the two new conformance cases) and the only unexpected outcome is
`compile-budget`, hello +22.6%, which main has on its own since the parMap commit
(`2c623991`); `trust:std/toml.fpr` stays a known failure.

## Not done here

- QOS (its compiler pin predates all of this) and the app repos.
- The keypad bug the QOS search found: `programs/mods/matrixkpd.fpr` `nth0` returns -1 for
  a short user pin map, which `kpScan1` then drives as pin -1.
- New checked indexers (`List.at`, a string-first `slice`, string-first `std/binary`
  readers) are design choices for the FAILURE-MODES `xs ! i` plan; not added.
- An alias on a named parameter that has no predicate of its own reports the alias's
  binder name (`n`), because the AST keeps no names for unconstrained parameters.
