# Large Ints as map keys

Implemented 23 December 2026. The defect that
[large Ints in linear vectors](2026-12-23-LARGE-INTS-IN-LINEAR-VECTORS.md) left open, and
wider than that page says: it is not only the linear map.

## A map with Int keys takes every Int

```
Map.insert (2 ^ 70) "big" Map.ints                                # std/map
Map.Lin.insert (2 ^ 70) "big" (Map.Lin.ints Unit)                 # its linear form
L.fold (fn m x -> SortedMap.insertWith add (x * big) 1 m) SortedMap.ints xs
```

**Before,** each of these stopped a native program with "intHash: not an Int" or "an
Int-keyed map got a non-Int key". Sol ran them. The third names no hash table at all: the
compiler builds such a fold's map in one
([owned map folds](2026-11-18-OWNED-MAP-FOLDS.md)). FixedMap stopped as well.

**Now:**

- **The hash** of an Int is that of its low word in two's complement (64 bits on 64-bit
  machines), as in Sol, bit for bit. Small Ints keep their hashes, so no order of entries
  changes. `42` and `2 ^ 70 + 42` have one hash; keys are compared by value after it.
- **The key column** of a linear table holds a large key as a wide column does: a marked
  address (`VK_WIDE` in `runtime/vec_layout.h`). Small keys stay raw words.
- **Memory.** A linear table stays in place over a loop's turns, and only what it refers to
  is copied out of a turn's memory. A table that has taken a large key is now looked
  through for keys too, and the copies are written back marked
  (`runtime/xfer.inc`). A table with small keys only is not. 1.2 million turns with large
  keys peak at 5.5 MB, as 30,000 do.

**Cost:** 0.4% more instructions in `tests/std/maplin.fpr`, which does little but map
operations with small keys and Strings.

## Tests

- Conformance, natively and in Sol, with Python's results as the expected ones:
  `map-large-int-key` (the four kinds of map, keys that differ by 2^64 or in the sign, and
  the folds that the compiler rewrites) and `map-large-int-turns` (a receive loop, a
  recursive loop and a message, with garbage in each turn).
