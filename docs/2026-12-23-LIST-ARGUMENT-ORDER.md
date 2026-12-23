# One argument order for the built-in List

Implemented 23 December 2026. This changes what existing native programs mean.

A program that does not name `List` itself (no `List = use "std/list".`) uses the built-in one.
Three of its operations took their arguments in another order natively than in Sol:

| | native before | native now, Sol, `std/list` |
| --- | --- | --- |
| fold | `List.fold (fn x acc -> ...) z xs` | `List.fold (fn acc x -> ...) z xs` |
| take | `List.take xs n` | `List.take n xs` |
| drop | `List.drop xs n` | `List.drop n xs` |

`List.fold (fn m x -> m * 10 + x) 0 [1, 2, 3]` was 60 natively and 123 in Sol, with no message.
It is 123 on both sides.

**Why this order.** Sol and `std/list` already had it, and so did the compiler's own rewrite of
[map folds](2026-11-18-OWNED-MAP-FOLDS.md), which therefore never applied to the built-in fold.
In the owner's repositories 877 uses in Sol scripts have it, against 101 native uses of the other.
The [feature audit](2026-11-18-FEATURE-SET-AUDIT.md) of November asked for the change.

## Moving a program

Swap the two parameters of the step, or the two arguments of `take` and `drop`:

```
total = xs |> List.fold (fn x acc -> acc + x.price) 0.     # before
total = xs |> List.fold (fn acc x -> acc + x.price) 0.     # now
```

- **What the compiler finds.** A `take` or `drop` in the old order is always a type error. So is
  a fold whose element and result have different types. Of 87 folds in QOS, Terra II and `hdl`,
  switched one at a time, it refused 86.
- **What it cannot find.** A fold whose element and result can have one type compiles and may
  give another result: `fn x acc -> acc - x` on Ints. A step like `fn x acc -> acc + x` does not
  care. In those repositories the one case is `play` in QOS's `programs/mods/sfx.fpr`.
- **When.** A program changes when it moves to a toolchain with this change. QOS, Terra II and
  `hdl` name older ones and have not been changed.

The bare functions `listFold`, `listTake` and `listDrop` of the native prelude keep their order.
Sol has no functions of those names.

**Cost:** none measured. Folds with a known step and with one chosen at run time take the
same instructions as before, within 0.1%.

Conformance case, natively and in Sol, with Python's results: `list-argument-order`.
