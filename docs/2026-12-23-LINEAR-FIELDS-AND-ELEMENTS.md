# Linear values in fields and in collections

Implemented 23 December 2026, after
[comparison, statement results and constants](2026-12-23-LINEAR-COMPARISON-AND-RESULTS.md),
which found both gaps. A type is now as linear as what its fields hold, with or
without the `1`. A built-in that would copy or lose an element of a collection takes
no linear one.

## Refused now

| Program | Because |
| --- | --- |
| `size b + size b`, after `Buf = Type (Buf (Vector 1 Int)).` and `b = Buf v` | a `Buf` holds a vector, so it is used once |
| `dup b`, `b == c`, `"{b}"`, `f = fn n -> size b + n; f 1 + f 2` | what holds for the vector holds for the `Buf` |
| `_ = Sys.loop (Live p) turn`, after `Serving = Type (Live Proc \| Done).` | the loop answers its state, and that type can hold a process |
| `Vector.Lin.get 0 rows`, for a vector of vectors | the row would be in the vector and in the answer |
| `Vector.Lin.set 0 row rows`, `Vector.Lin.free rows` | the replaced row, or all of them, would be lost |
| `boxes ! 0` | the other boxes would be lost |
| `store (Box 1)`, after `store : a -> Int.` with no definition | the type does not say what the function does with the box |

All of these were accepted. Natively, using a `Buf` twice, or a row that was also
freed, ended the program ("not a Vector"). In Sol the same programs gave an answer,
because the VM collects.

An error about such a type says why, since its declaration does not:

> linear variable 'b' used 2 time(s), expected exactly 1; `Buf` is linear because a
> field of it holds a `Vector 1`

## Fields

A field counts through other types, records, lists, type parameters, aliases and
recursion. Three things in a field do not count, because the value does not own them:

- what a function takes or gives back (`Maker = Type (Maker (Int -> Box)).`);
- what an actor's mailbox takes (`Actor Box`);
- the payload of an `Inf`, which is only made when it is forced.

**When to write the `1`.** Only where a value stands for something that its fields do
not show, as the number in a handle does: `Box 1 = Type (Box Int).` It is not needed
on a type that holds such a value.

**A type that holds a `Reply` owes the answer**, now also when it is declared with
the `1`, which used to hide it. A state that holds one was refused by `serveEach`
only without the `1`
([typed actors, T4](2026-12-13-TYPED-ACTORS-T4.md)).

### The result of a loop

`Sys.loop` answers its last state. Where the state's type can hold an owner, `_`
would lose it, even if the program always ends the loop without one. Take the result
apart:

```
Serving = Type (Live Proc | Done).

watch proc =
  case Sys.loop (Live proc) turn of
      Done -> Unit
    | Live p -> _ = stop p; Unit.     # not reached: the loop ends with Done
```

The second arm is also what keeps the program right if a later change ends the loop
early.

`serve` and `serveEach` now take a state that owns something. They discarded their
loop's result with `_`, so a state of a type declared with the `1` was refused.

## Collections

| Collection | Takes linear elements | Refuses them |
| --- | --- | --- |
| `Vector 1 a` | `fromList`, `push`, `len`, `map`, `mapSame`, `split`, `freeze`, `toList` | `get`, `at`, `set`, `put`, `fold`, `filter`, `free`, `dup`, `copyInto`, sorting, arithmetic |
| `Vector a` | `fromList`, `push`, `map`, `fold`, `toList` | `len`, `get`, `set`, `filter` |
| `List a` | `case`, and any function whose body uses each element once | `xs ! i`, sorting |
| `Map 1 k v`, `FixedMap k v` | `size`, and `insertWith` for `Map 1` | everything that gives a value back, replaces or frees one; any key |

To read or release the elements, take them out:

```
rows |> Vector.Lin.toList |> List.map Vector.Lin.free
```

No map gives a linear value back. Keep the owners in a list or a vector, and their
positions in the map.

**A function without a definition** is known by its signature alone. Where that has a
type variable it takes plain data, because the type cannot say that the value is used
once. A linear type that the signature names (`close : Handle -> Unit.`) is taken as
before.

**One exception.** `Stream.foldLines`, `foldChunks` and `foldCsv` take a linear state,
such as a `ByteWriter`, although an `Err` comes back without it. Nothing stays open:
the writer closes with its statement. Scripts are written that way
([csv-to-jsonlines.sol](../sol/scripts/text/csv-to-jsonlines.sol)).

## Corrected on the way

- **Coeffects.** One whose type holds a linear value in a list, a record or a field is
  refused, as one of a linear type was. In Sol a `Coeffect (Vector 1 Int)` was accepted.
- **Types from an imported module in Sol.** After `M = use "m"`, a field of type `M.T`
  in a declared type was not found by the checks.
- **Sol's `log`** printed a linear value and lost it. It takes plain data, as `print`
  does.
- **A script's own `drop`** is judged by its body, not by the built-in of that name.
- **The advice for a value lost by `_`** was to `drop` it, which is refused too. It now
  names the type's own consumer.

## Constants: decided

A top-level constant that holds a linear value stays accepted and is evaluated at
every reference: after `g = Box 7.`, `free g + free g` uses two boxes. It is an
exception to the 26 November decision that a pure constant may be evaluated once
([semantics §4](2026-11-26-V1-SEMANTICS.md)). Whoever implements that decision has to
leave out the constants that hold a linear value; the conformance case
`lin-constant-each-use` fails otherwise.

## How it is checked

- `Frontend/LinearTypes.hs`, `owners`, reads off the declarations what each type holds
  in its fields. It works upwards from the owners, so a program pays for the types that
  hold one.
- `Ownership/Shape.hs`, `ofType`, gives a type its owners as further arguments of its
  shape. Every rule for "a generic type used at an owner" then applies.
- `Ownership/Primitives.hs` says for each function without a body, and each of its type
  variables, what becomes of a value there. Both front ends use it.
- `Frontend/Linearity.hs`, `globalShape`, puts the last two together.

None of this changes the code that is made: 127 programs of this repository, every
fourth one, compile to the same assembly as before. Checking a program allocates 0.15%
more (`examples/pos1.fpr`).

**Adding a built-in** whose parameters have a type variable now needs a row in
`Ownership/Primitives.hs`. Without one it takes plain data only, and the unit suite
`Diagnostics` fails and names it.

## Existing code

Two places used a gap.

- **This repository**, 1,309 programs and scripts: `sol/examples/nn.sol` put a vector
  into a vector, read it with `get` and freed both. It moves the row out now. No other
  file changed verdict.
- **The other projects**, 1,859 files: 41 are refused, all for one function that they
  share, `serve` in QOS's `programs/mods/runprog.fpr`. It discards the result of a loop
  whose state can hold a process. QOS builds with a pinned compiler, so nothing breaks
  there until it moves to this one; then `serve` needs the `case` shown above.

## Tests

The conformance cases `lin-field-*`, `lin-elements-moved`, `lin-vector-*`,
`lin-list-index`, `lin-map-value` and `lin-without-body`; 30 more wrong programs in
`tests/sol-checks/ownership.sol`; the REPL in `sol-session-functions.sol`; and the unit
suites `Diagnostics` (which types hold an owner, a row for every built-in) and
`EffectsCheck`.

## Not covered

- **The value of `main`, of a statement with no name, and of an actor's body** may be
  linear and is dropped.
- **A path that ends in `error`** owes nothing.
- **A script marked `# sol:notypes`** has no inferred types, so less is seen there.
- **A function type in a constructor's field** cannot hold a single-use closure, for a
  type that is linear through another field too.
