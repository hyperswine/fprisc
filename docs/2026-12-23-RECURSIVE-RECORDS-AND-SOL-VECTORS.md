# Records that contain themselves, and Sol's vectors of sum types

Implemented 23 December 2026. Two defects found while checking
[linear values in fields and in collections](2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md),
and five tests of the standard library that no check ran.

## A record that contains itself is refused

```
Dir = Record { name : String, subs : List Dir }.
```

> files.fpr:1: the record Dir contains itself, in field subs: a record's name only
> stands for its fields, and these would never end; use a constructor instead,
> `Dir = Type (Dir { ... }).`

**Before,** the compiler wrote the fields out wherever a signature or a constructor
named the record, until the memory of the machine was used up, and said nothing. So did
Sol and the editor.

**Why it is refused and not supported.** A record is its fields: `P = Record { x : Int }.`
and `Q = Record { x : Int }.` are one type, and `{ x = 1 }` is of it without saying so
([record names in signatures](2026-12-10-RECORD-NAMES-IN-SIGNATURES.md)). A recursive
type needs a name that stays, and a constructor gives it one:

```
Dir = Type (Dir { name : String, subs : List Dir }).

names : unsafe Dir -> List String .
names d = case d of Dir { name, subs } -> name :: L.concat (List.map names subs).
```

**What counts** is the record's name anywhere in its own fields: in a list, a tuple, a
function's type, the argument of a generic type, or by way of other records. Of two
records that contain each other one is reported, since the other has an end once the
first is changed. A declared type on the way ends it as well. This is accepted:

```
Item = Record { label : String, menu : Menu }.
Menu = Type (Closed | Open (List Item)).
```

**Where.** At the declaration, also when nothing names the record. Such a declaration
used to compile as long as no signature mentioned it. None of the 1,061 records in this
repository and the other projects contains itself.

**A limit that stays.** A record's fields are written out at each mention. If every
record has two fields of the record before it, each step doubles the size: 16 steps take
2 seconds to check, 20 steps 81 seconds and 3.6 GB. A constructor ends that too.

## A linear vector in Sol takes every constructor

After `Slot = Type (Full Int | Free).`, `Vector.Lin.fromList [Full 1, Free]` stopped a
Sol program with "expected product <65.0 ...>, got Free". Natively it works.

The VM chooses a vector's layout by its first element. An Int gets a column of raw
numbers. A tuple, a record or a value of a type's first constructor gets a column for
each field, so that the JIT and the GPU read numbers in place. That is a guess: one
element shows neither the other constructors of its type nor, after
`Note = Type (Show x | Stop).`, what else a field may hold. A value that did not fit
stopped the program, in `push`, `set`, `map`, `fromList` and the parallel collections.

Such a value now changes the layout (`fitRow` in `sol-vm/Sol/Val.hs`): one column for a
field, all columns for another constructor. What the vector holds is copied once for it,
and from then on that column, or the vector, holds plain values, which take anything.
Large Ints were already treated this way.

A vector whose elements all fit costs what it did: 300,000 pushes take 0.69 s for Ints
and 0.89 s for a constructor with two fields, within 3% of before. One that has changed
its layout is not taken by the JIT, which could not take it before either.

## The standard library's Sol tests run

`tests/std` has six Sol scripts, and only `solpvector.sol` was in a check. The new check
`std-sol` runs the other five and compares what each prints with the `.expected` beside
it. It also runs `solparallel.sol` with its arguments `fail` and `recover`, which nothing
did. A script without an expected output fails the check, so the next one cannot be
forgotten. All five passed as they were.

## Found on the way, not changed

The first two were changed the same day:
[large Ints in linear vectors](2026-12-23-LARGE-INTS-IN-LINEAR-VECTORS.md).

- **Native linear vectors and large Ints.** `Vector.Lin.fromList [1, 2 ^ 70]` stops a
  native program with "Int vector got a non-Int", and so does a large Int in a field of
  a record or tuple whose first value there was small. A column of raw numbers holds 63
  bits. This is the same guess as Sol's, which prints the vector.
- **An empty text to look for.** `S.contains "" s` is `True` natively and `False` in
  Sol; `S.indexOf` answers `Some 0` and `None`.
- **`Vector.Lin.dup`** does not exist in Sol.

## Tests

- Conformance, natively and in Sol: `record-contains-itself`, `record-contains-others`,
  `record-recursive`, `vector-lin-any-constructor`.
- The unit suite `Diagnostics`, `recordChecks`: which records are reported and by which
  way, and that this is all that a program is told.
- The Sol check `std-sol`.
- Outside the repository: 80 random programs, of ten functions each, that move elements
  of 14 types through linear vectors of up to 480 elements print the same natively and
  in Sol. Of the 8,000 random programs on linear values in fields and collections, 143
  stopped in Sol at this defect; none does now.
