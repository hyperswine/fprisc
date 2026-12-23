# Large Ints in linear vectors, and an empty text to look for

Implemented 23 December 2026. Two differences between native code and Sol that
[records that contain themselves](2026-12-23-RECURSIVE-RECORDS-AND-SOL-VECTORS.md)
left open, and a defect of `Sys.loopWith` found on the way.

## A linear vector takes every Int

```
Vector.Lin.fromList [1, 2 ^ 70]                      # stopped the program
Vector.Lin.map (fn x -> x * 4611686018427387903) (Vector.Lin.fromList [1, 2, 3])
                                                     # [4611686018427387903, 268337414380, 268337414396]
```

An `Int` has no largest value. A native linear vector keeps a column of Ints as raw
machine words, which hold 63 bits, and the first value stored fixed that layout.

**Before,** a large Int stopped the program in the operations written in C. Code the
compiler makes itself was worse: a `map` whose results left the small range, a `map` over
one field of a tuple or record, and sums over them could give wrong numbers and say
nothing. The page of the same day called this a crash only. That was wrong.

**Now** the column becomes *wide* at the first large Int (`VK_WIDE` in
`runtime/vec_layout.h`):

- Its small Ints stay the raw words they were. Nothing is rewritten, so a loop that is
  running over the column, and looked at its layout before, still reads and writes them.
- A large Int is the address of its heap value, marked in the top two bits (`01`), which
  are equal in every small Int.
- The kind says that the column is not raw. Whoever copies a vector (messages, a loop's
  turn, regions) therefore looks into it, through `vcell_value` and `vcell_word`.

**Compiled code.** A read from an Int column tests that the word is a small Int
(`OSmallWord` in `Codegen.IR`: one addition that may overflow, and a branch). The test is
left out in a function where nothing can widen a column (`expandViews` in
`Codegen.VectorRead`). A column loop stores a result that does not fit through the
runtime, and the loop that takes two elements at a time gives both back to the ordinary
loop when one does not fit.

**Cost,** in instructions executed (arm64):

| program | before to after |
| --- | --- |
| `vecread`, which only reads and adds | +5.0% |
| `fannkuchredux` 9 | +4.5% |
| `traversals` | +0.3% |
| `spectralnorm`, `nbody`, `fasta`, `sha`, `byteloop`, `fib`, `mixed_locals` | within 0.2% |

**Not changed.** `Vector.Lin.Experimental.*` works on machine words by design, and refuses
a vector that holds a large Int. `Vector.Lin.pack` refuses one that is not a byte.

**For QOS.** The memory plane copies vectors, so its version is 6 (7 with compact cells):
a kernel and an app built on either side of this change refuse each other. QOS also reads
a column itself, in `gfx_vec_int_at` (`hal/unix/gfx_scene.inc`). When its fprisc pin moves
past this change, that function has to refuse or decode a column of kind `VK_WIDE`.

## Sys.loopWith keeps what a step stores

`Sys.loopWith buffer state step` frees each step's memory and keeps the buffer. A String
or any other heap value that a step made and stored in the buffer was left in the memory
that went. The program went on with whatever was written there next: a buffer of eight
different Strings came back as eight times the last one.

After each step the runtime now copies into the loop's own memory what the step stored
(`vec_settle` in `runtime/regions.inc`). A buffer of small Ints or floats holds no
references and pays nothing. For any other the runtime looks at each cell after every
step: 1.5 microseconds for 1,000 Strings. A value that is replaced stays allocated until
the loop ends.

## An empty text is found at the start

`S.contains "" s` is `True` and `S.indexOf "" s` is `Some 0`, natively and in Sol. Sol
answered `False` and `None`.

## Found on the way, not changed

- **A `Map 1` with Int keys** stops a native program at a large key ("an Int-keyed map got
  a non-Int key"). Sol takes it. It is a defect of the same kind in another table, and was
  changed the same day: [large Ints as map keys](2026-12-23-LARGE-INT-MAP-KEYS.md).
- **Printing a very large Int** natively takes time by the square of its length: 1.1
  million digits take over a minute.

## Tests

- Conformance, natively and in Sol: `vector-lin-large-int` (its expected output is also
  what Python computes) and `string-empty-search`.
- The unit suite `TypedIR`: the shape of the two-at-a-time loop, and `OSmallWord`.
- The Sol check `region-close` runs `tests/base/loopwithstored.fpr`. Sol has no
  `Sys.loopWith`.
- Outside the repository: random programs that move Ints near and past the edge of the
  small range through linear vectors, loops, tuples and messages. All print the same
  natively and in Sol; the first 24 of them all stopped before this change.
