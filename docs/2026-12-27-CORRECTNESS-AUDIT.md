# Compiler correctness audit

2026-12-27 · FP-RISC baseline `74b62fa0` · local fixes and regression coverage

The audit covers integer overflow proofs, division simplification and RISC-V
raw integer adapters. Paths below name functions because the original line
numbers referred to an older checkout. FP-RISC `Int` uses floor division.
A raw `TInt` must fit the tagged range. An exact `TVal` may instead hold a
heap integer. Removing a checked operation can lose a trap. Removing an
`OArithFits` branch can also bypass promotion.

| Finding | Priority | Evidence before the fix |
|---|---|---|
| C1 · Lower-bound offset | P0 | Optimizer removed a required multiplication check in dynamic IR |
| C2 · Floor threshold | P0 | Optimizer removed a required subtraction check at equality |
| C3 · Quotient product | P1 | Simplifier emitted unchecked multiplication in constructed IR |
| C4 · Raw division | P0 | RV64 QEMU executed incorrect compiled results |
| C5 · Operand tags and width | P1 for tags, defensive for width | Missing tag guards in RV64 assembly. The driver rejects RV32 raw units |

## C1 and C2 · Interval proofs

In `compiler/Codegen/Interval.hs`, a fact `(q,x,c)` means `q - x <= c`.
For positive k and q = floor(a/k), this gives

    x*k >= q*k - c*k >= a - (k-1) - c*k

**C1.** The previous `divMulLB` added the offset. With dynamic m <= 0,
q = floor(m/10), x = q - 5 and an explicit x <= 0 guard, the upper
bound also passes. At m = -2^62 the product is 56 below the lower limit.
The original all-literal example can fold before the interval pass. The
regression uses a dynamic numerator. The correction subtracts c*k.

**C2.** In `quotSubSafe`, substitute a = m + r and subtract r. The lower
bound becomes `lm - (k-1) - c*k` where lm bounds m from below. The previous
proof used truncation. At m = -2^62, k = 10 and r = 9, x = floor((m+r)/10)
is -461168601842738790. The product fits but subtracting 9 underflows by 5.
The new proof checks the full bound. A strict comparison (c <= -1) still
covers the rounding loss. The upper-bound counterpart is conservative for
floor division.

## C3 · Checked remainder expansion

`compiler/Codegen/Simplify.hs` still simplifies division by a small literal
other than 0 and -1. The product in `(x / d) * d` can exceed the tagged
range even though the quotient and mathematical remainder fit. For x = -2^62
and d = 3 the product is -2^62 - 2. For x = 2^62 - 1 and d = -5 it is
2^62 + 1. The paired multiplication and subtraction shortcut now requires a
positive power of two. The lower limit is divisible by d and the rounded
product lies between that limit and x. The remainder is between 0 and d-1.

C1–C3 were reproduced at the IR level. The tests do not establish that every
source-level spelling takes this path. In particular, `RawInts` normally
emits separate fit tests before unchecked operations.

## C4 and C5 · RV64 raw arithmetic

**C4.** The old `rvRawAdapter` used the RISC-V truncating divide. A guarded
raw function compiled for RV64 and run in QEMU returned 0, -2 and -2 for
(-1,2), (-7,3) and (7,-3). The required floor results are -1, -3 and -3.
Exact and positive controls (-6,3) and (7,3) gave -2 and 2.

**C5.** A first operation can promote in the core runtime. At top = 2^62 - 1,
`top + 1` must be represented outside the immediate range. Subsequent
addition, subtraction, multiplication or division must preserve the original
operands on fallback. The former unguarded shifts could treat a pointer as
a number. The C adapter delegates to the core primitives in
`runtime/prims.inc`. The raw unit's own allocation restrictions do not
guarantee the behavior of every linked runtime.

The raw and ordinary paths in `compiler/Codegen/Target/RV.hs` now share
`checkedTaggedArith` and `exactSmall`. They test both tags before untagging,
adjust a nonexact quotient when remainder and divisor have opposite signs,
and derive the multiplication sign shift from the target word size. Each
path retains its own slow call. `Compiler/Compile/Target.hs` rejects RV32
raw units before selection. The old shift by 63 was a portability hazard,
not a reproduced RV32 assembly failure. This change does not enable RV32 raw.

## Regression coverage

- `tests/Interval.hs` checks both widths, including the strict comparison
  and aligned product controls.
- `tests/sol-checks/bare-metal.sol` builds the raw probe in
  `tests/baremetal/raw_i32.fpr` and `raw_i32_probe.c`. It exercises floor
  division and four promoted intermediates against the core runtime in RV64 QEMU.
- The original review also inspected AArch64 constant subtraction, guarded
  shifts, I64 speculation, Sol power-of-two checks and precondition handling.
  No additional defect was reported there. Those observations do not certify
  the entire passes.

## Verification on 2026-12-27

The local compiler passed Interval, RawInts, InlineCalls, OptRegression,
SelectedIR and TypedIR. The bare-metal Sol suite passed with the rebuilt
compiler's Sol interpreter. The RV64 probe covers opposite-sign division,
exact division, same-sign controls and a promoted integer in either operand
position. The interval suite checks both arithmetic instructions and fit
branches at W32 and W64.

The QOS Native run used QOS `cfe45e57` and its compatible FP-RISC
`d6419f04` with the P1 changes and C1–C5 backported for this run. Single-hart
RV32 QEMU passed the concurrent image and lifetime test, refused a wrong-width
image, and completed the desktop handoff with 26 game frames, 201 faces,
a save and return, and page mask 15. These were the three workloads from
the earlier comparison. The full QOS test suite was outside this run.

The rebuild reused the previous allocation profiles, text offsets and
package manifests for comparison, including their original SDK digest
fields. Both test kernels, all four app archives and the compressed pack
matched the earlier SHA-256 values byte for byte. The Tang Nano 20K verified
slot 6 (CRC32 2fe3fcf1) before replay. No application pack or FPGA flash
was rewritten. The desktop can update the paging journal.

| 72 MHz cache | Desktop scripts | Extra replays | Presentations | Scan misses | Median End/Home (20 inputs) |
|---|---:|---:|---:|---:|---:|
| direct-mapped | 9/9 | 4 | 76 | 0 | 174.6 ms |
| two-way | 9/9 | 4 | 76 | 0 | 167.2 ms |

Latency runs from input consumption to frame flip and excludes UART delay.
The current HDL checkout differed from the earlier trial. These are
regression checks without a controlled performance comparison. The board
logs verify scripted behavior and scan counters. They do not establish
panel readability. The arithmetic regressions exercise the actual fixes,
including RV64 raw code that the RV32 desktop does not run.

The ordered window state reports agreed. Frame signatures matched on 58
of 76 pairs. Time-dependent content can differ between runs. QLink confirmed
HDMI off before the volatile quiet image was restored.

## Review comment, 27 December 2026

The fixes and targeted regressions landed in `398a3b64`. C4 has an end-to-end wrong-answer witness on RV64. The interval fixtures exercise C1–C3 directly. Matching RV32 desktop images provide compatibility evidence for those workloads.
