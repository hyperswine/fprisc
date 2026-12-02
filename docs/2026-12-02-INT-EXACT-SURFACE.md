# `Int` is exact at its surface: literals, shifts, float conversion, `parseInt`

2 December 2026. The four defects of the
[`Int` amendment](2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md), A7. All four are closed.

## Literals

A decimal literal has any size. The lexer no longer refuses one past
`4611686018427387903` (`compiler/Frontend/Lexer.hs`).

A literal past the small range is an immortal big-integer object in the
unit's data, made once (`OBigInt` in `Codegen.IR`, emitted by
`Codegen.Target.Common.bigIntObject` as runtime/fpr.h's `bigint_t`: type
9009, sign, limb count, 64-bit limbs; a 32-bit word pads before the limbs).
All three backends load it by label, as they do a string literal. A literal
pattern of that size compares by value.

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

With a literal count, which is how std and QOS write their shifts, the
generated code is as short as before:

- **To the left** by `k`, it is the exact product by the constant `2^k`, so
  the range pass and the raw-Int loop copies read it, and an unchecked
  product by a power of two becomes one left shift by an immediate
  (`OShlImm`, in the pass `fold-constant-arithmetic`).
- **To the right** by `k`, the floor of the quotient by `2^k` is the
  arithmetic shift, so a small value needs no sign test. A raw operand stays
  raw (`OSarImm`); a tagged one is tested for being small, untagged, shifted
  and tagged.

Measured on an M4 (best of five, the same output):

| Workload | Before (572ebb32) | Now |
|---|---|---|
| bit mixing, 3 shifts a step, 3e8 steps | 0.44 s | 0.36 s |
| `std/digest` SHA-256, 2e5 digests | 0.98 s | 0.96 s |

The first version of this change, with the shifts on the general exact
path, was 25% slower on both.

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
bits at a shift of at most 60, where both shifts agree. QOS's users are in
`programs/mods/fprlive.fpr` and agree for the same reasons.

## Float to `Int`

`F64.toInt` and `F32.toInt` truncate toward zero, are exact for every finite
value, and answer an `Option`, as §1.8 of the core spec says
(`runtime/numeric.inc`): `F64.toInt 1.0e30` is
`Some 1000000000000000019884624838656`, and NaN and the infinities are
`None`. Sol is the same. `std/math`'s `truncate`, `floor`, `ceiling` and
`round` answer an `Option` too.

Callers changed: the float tests, the two Benchmarks Game programs, the
`dtree` and `parmap` tests, `loopcalls`, `extbase`, the raw-Int and layout
Sol checks, and the WebAssembly interpreter example. Outside this tree:
`terra-ii/training/fullmcts.fpr` and a QOS evidence file under `docs/` call
`F64.toInt` and will need a `case` when they next build against this
compiler. The program files under `docs/perf/` are measurement records and
were left as written.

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

No signature changed. One caller here relied on the lenient parse:
`examples/printer-dashboard/care.fpr` parsed a row's id before testing that
it was digits; it now tests first.

QOS's native callers were read (its Sol scripts already had this meaning).
The editor, the terminal, the Spectre boot shell, the Files service's stats
reader and the Qlog memory test parse a number that more text may follow, or
text that may not be a number; each now reads the leading digits explicitly
(`leadInt`), which gives the same answers under both meanings, so QOS works
with the compiler it pins today and with this one. Two hash-pinned QOS
modules, `std/fs` and `std/storageprotocol`, parse a generation number from
a frame QOS's own storage server writes and check it by printing it back;
editing them changes their identity for every module that pins them, so they
were left until those modules are next committed. A malformed frame there
now stops the program instead of being reported.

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
- The big-integer object was checked in the A64 assembly and the RV32
  assembly, and the x86-64 and RV64 output assembles.

`codegenRev` is 268.
