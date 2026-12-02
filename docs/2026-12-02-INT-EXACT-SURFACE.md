# `Int` is exact at its surface: literals, shifts, float conversion, `parseInt`

2 December 2026. The four defects of the
[`Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md), A7. All four are closed.

## Literals

A decimal literal has any size. The lexer no longer refuses one past
`4611686018427387903` (`compiler/Frontend/Lexer.hs`).

A literal past the small range is built where it is lowered
(`compiler/Codegen/Lower.hs`): high part times a small base plus low part, by
the exact `*` and `+`. So it is a big integer made each time the expression
runs, and a unit that may not promote refuses it as it refuses any promotion.
A literal pattern of that size compares by value. On RV32 the same rule
applies past the 31-bit range.

Not done: a static big-integer constant, built once. A large literal in a
loop allocates on every pass.

## Shifts

`BITSHIFTL a k` is `a * 2^k` and `BITSHIFTR a k` is `floor (a / 2^k)`, on any
`Int`, for any `k >= 0`. A negative count stops the program with
`BITSHIFTL: shift must not be negative` (Q15: a precondition, not a mask).

- **Runtime.** `fpr_int_shl` and `fpr_int_shr` in `runtime/bigint.inc`, on
  limbs. A shift whose result no memory holds stops with
  `Int: shift size overflow`. `runtime/bits.c` calls them.
- **Generated code.** `Codegen.Lower.exactShift` is an inline path with the C
  entry behind it. To the left, for a count in `0..61`, it is the exact
  multiplication by `2^k`, so a result past the small range promotes. To the
  right, for a small value that is not negative and a count in `0..61`, it is
  the machine shift. Everything else calls the C entry.
- **Sol** has the same meaning (`sol-vm/Sol/Hal.hs`).

What changed for existing programs:

| Case | Before | Now |
|---|---|---|
| `BITSHIFTL 3 63` | `0` (high bits dropped) | `27670116110564327424` |
| `BITSHIFTR (0 - 7) 1` | a logical shift of the 64-bit pattern | `-4` |
| count `64` or more | a trap | the exact answer |
| a big-integer operand | `not an Int` | the exact answer |

A program that relied on a left shift dropping bits, or on a right shift of a
negative value being logical, changes its answers. std's users were read:
`std/digest` masks to 32 bits before it shifts, and `std/hashmap` takes four
bits at a shift of at most 60, where both shifts agree.

The result of a shift is now a tagged value, where it was a raw word. A
`band` of it takes the tagged path. Not measured.

## Float to `Int`

`F64.toInt` and `F32.toInt` truncate toward zero and are exact for every
finite value (`runtime/numeric.inc`): `F64.toInt 1.0e30` is
`1000000000000000019884624838656`. NaN and the infinities stop the program
with `float.toInt: not a finite number`. Sol was already exact; its message
now matches.

Not done: §1.8 of the core spec gives this conversion an `Option` result. The
signature is unchanged, and the non-finite cases are a trap.

## `parseInt`

Decided by Jack on 2 December, after the question at the end of the first
version of this page: **native `parseInt` takes Sol's meaning.** This
replaces A10.5 of the amendment (`Option Int`).

`parseInt : String -> Int` reads a whole decimal integer of any size: spaces,
an optional `-`, at least one digit, then spaces, tabs or line ends. Anything
else stops the program with `parseInt: not an integer: "..."`.

- **Before, native:** it stopped reading at the first character that was not
  a digit and at the digit that would pass `2^62 - 1`, and answered what it
  had. `parseInt "12abc"` was `12`, `parseInt ""` was `0`, and
  `parseInt "99999999999999999999999"` was `999999999999999999`.
- **Before, Sol:** `parseInt` already stopped the program, but through
  Haskell's reader, which also took `0x1F`. Sol now uses the same decimal
  rule (`Try.parseInt` and `Try.parseNum` too).
- **The checked parses answer a `Result`** and are unchanged in shape:
  `String.toInt` (whole string, no spaces) now reads any size, where it
  answered "out of range" past the small range; Sol's `Try.parseInt`. The
  prelude's `wireInt` still refuses a value past 63 bits, on purpose: it
  reads untrusted wire input.

No signature and no caller changed. One caller relied on the lenient parse:
`examples/printer-dashboard/care.fpr` parsed a row's id before testing that
it was digits; it now tests first. QOS's 53 uses were not read; a QOS caller
that passes text which is not a number will stop where it used to get a
partial answer, at QOS's next pin move.

Why not `Option`: Sol's `parseInt` already stopped the program, the checked
parses already answer a `Result`, and about 200 callers across three
repositories would have changed.

## Checks

- `tests/conformance/int-exact-surface.fpr`: literals at and past the edge,
  a literal pattern, shifts both ways on small, negative and big values with
  counts through and past the word, round trips, float truncation, long
  parses, `String.toInt` past the small range, and text that is not an integer
  (exit 1).
- `tests/TypedIR.hs`: the evaluator's shifts are the exact ones, at 64 and at
  32 bits, with the trap for a negative count; a literal past the 31-bit
  range lowers and evaluates on RV32, where it was refused.
- Every native answer in the conformance case was compared with Python's
  integers by hand.

`codegenRev` is 267.
