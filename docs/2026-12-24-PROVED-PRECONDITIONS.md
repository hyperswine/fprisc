# Builtin code proves its preconditions

Implemented 24 December 2026: rule 3 of [v1.0 semantics](2026-11-26-V1-SEMANTICS.md) §7
(decided 26 November). Rules 1, 2 and 4 were already in the compiler.

## The rule

| A precondition that is | Builtin, and functions with a time budget | Base and above |
| --- | --- | --- |
| proved | costs nothing | costs nothing |
| false whatever the arguments | refused | refused |
| not proved | **refused** | one run-time check, reported |

**Before,** a Builtin program with an unproved precondition compiled, with the note
"runtime check inserted". **Now:**

```
profile builtin.
need : (n : Int | n > 0) -> Int.
need n = n.
wrap : Int -> Int.
wrap x = need x.
```

```
in wrap: need requires (n > 0), which is not proved here (profile builtin has no run-time
check: guard the call, or state it as a precondition of wrap)
```

Either fix works: `wrap x = if x > 0 then need x else 0`, or
`wrap : (x : Int | x > 0) -> Int`, which hands the question to `wrap`'s callers.

It covers a function's own preconditions, `require`, a promised result, and what the
built-in operations need: a divisor that is not zero (`/` and `%` on `Int`, `div` and `rem`
on `I32` and `I64`), a bit index inside its word and a shift count that is in range.

- **A division is judged once its type is known.** `a / b` on floats needs nothing.
- **An index into a list, a String or a vector keeps its run-time guard in Builtin too,** for
  now: the prelude and the std modules that Builtin compiles hold 124 unproved ones (139 when it was decided), and their count may only
  fall ([decision](2026-12-25-INDEXING-DECISION.md)). One that must miss is refused.
- **A function with a time budget** is one that a `budget` line of a manifest names. That is
  the "bounded unit" of rule 3, as the
  [WCET intent](2026-12-12-WCET-TARGET-MANIFEST-INTENT.md) D3 recommends. Every check it can
  reach must be proved, in any profile ([cost verdicts](2026-12-24-COST-VERDICTS.md)).

## What the prover learned for it

- When `a or b` is false, both are false: after `if b <= 0 or b > 9 then … else …`, the
  `else` branch knows `b >= 1` and `b <= 9`.
- A named constant has its value: with `width = 32`, `k < width` proves `k < 32`. A program
  that divides by a constant that is 0 is now refused in every profile, by its name.
- What a branch that can never run asks for is asked by nobody (25 December). `if chunk > 0
  then n / chunk else n` with `chunk = 0` was refused, although it never divides. A constant,
  a literal's length and tests that contradict each other are seen.
- A comparison of floats that failed proves nothing, for one side may be NaN (25 December):
  after `if x < y then … else …` the `else` branch does not know `y <= x`.
- The right side of `a and b` knows that `a` holds, that of `a or b` that it does not
  (25 December): `x != 0 and 100 / x > 5`, `String.len s == 0 or String.at s 0 == 32`.
- An arm of a `case` on a number, a String or a length knows which value it is for, and a later
  arm which values it is not for: `case String.len s of 0 -> 0 | n -> String.at s (n - 1)`.
  An arm with a `when` may be passed over, so it tells the later arms nothing.
- `Vector.len v` is known like the length of a list or a String, in tests and under a name. A
  signature still cannot use it.
- An index is settled like any precondition: free where the facts put it in range, refused
  where they put it outside. Before, only an index known as a number could be refused.

## What moved

- `core/builtin.fpr`, `std/sha`, `std/wire`, `std/ed25519`, `std/std`, `std/tangnano20k/sd`
  and `std/tangnano20k/fat` state or guard what they rely on. `Std.backoff` stops with an
  error on an attempt that is not positive. In the 122 programs compared, the only change to
  generated code is that `ed25519` lost the checks that are now proved.
- `fpr wcet` compiles as Builtin, so a zero divisor cannot reach its image. A bound no longer
  assumes `no-trap` for one, and `sumTo` in `tests/wcet` is `bounded` where it was conditional.
- **hdl** needs no change. **QOS** needs one at its next compiler pin: `sourceId` in
  `hal/virt/plic.fpr` tests bit `k` of a register without knowing `k < 32`.

## Tests

- `builtin-preconds`: 22 programs, refused and accepted, for each kind of obligation.
- `Preconditions` (unit): the obligations each form leaves, and the new facts.
- `cost-verdicts`: the time budget. `wcet`: what each verdict assumes.
