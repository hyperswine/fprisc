# Linear values: comparison, statement results and constants

Implemented 23 December 2026, after
[linear parameters](2026-12-23-LINEAR-PARAMETERS.md). `==` and `!=` refuse a
linear value, and so does the named result of a Sol statement. A linear value in
a top-level constant stays accepted: it was recorded as a defect, and it is not
one. That it stays was decided later the same day, below.

## Refused now

| Program | Because |
| --- | --- |
| `Box 1 == Box 1`, `v != w`, `[Box 1] == []` | a comparison takes both values and hands neither back |
| `same (Box 1) (Box 1)`, after `same a b = a == b` | a function that compares values of any type takes no linear value there |
| `L.member (Box 1) boxes`, `List.map (fn b -> b == Box 1) boxes` | the same, through a library function or a lambda |
| `v = > Vector.Lin.fromList [1, 2, 3].` | a statement's result is one value for every later statement |
| `f = > mk 7.`, after `mk k = b = Box k; fn n -> free b + n` | the result holds a closure that holds one |

All of these were accepted before. A comparison was the one use of each value, and
released neither. A statement's result could be used twice, which gave a wrong
answer:

```sol
v = > Vector.Lin.fromList [1, 2, 3].
> print (Vector.Lin.toList (Vector.Lin.set 0 9 v)).    # [9, 2, 3]
> print (Vector.Lin.toList v).                         # [9, 2, 3] too: v was changed in place
```

## What to write

Give the type a comparison that hands both values back:

```
sameBox : Box -> Box -> (Bool, Box, Box) .
sameBox a b = case a of Box x -> (case b of Box y -> (x == y, Box x, Box y)).
```

What a linear value gives can be compared as before: `free a == free b`,
`Vector.Lin.toList v == [1, 2]`.

Use a linear value in the statement that makes it, and let the statement answer
plain data. That includes the handles `Serial` and `Child`, which are not valid in a
later statement anyway. A function that makes a linear value
(`mk = > fn k -> Box k.`) holds none, so it can be a result.

## How it is checked

- **Comparison** (`Frontend/Linearity.hs`, `linSExpr`): each side is asked to be
  plain data, with `demandOwnership`, as rendering is. A type variable passes the
  request on to the callers.
- **Statement results** (`applyName`): `x = > e.` is
  `x = Stmt.result i (fn _ -> e)`, and what the function gives back is asked the
  same.
- **The REPL** numbers its statements after inference, so the check now finds
  their types under the names they had before (`Sol/Main.hs`).

## A linear value in a constant: it stays

`g = Box 7.` then `free g + free g` is accepted. A nullary definition is evaluated
at every reference ([semantics §4](2026-11-26-V1-SEMANTICS.md)), so these are two
boxes, each used once. It gives the right answer natively, with `--release` and in
Sol, also inside a callback or a loop (case `lin-constant-each-use`).

**Decided 23 December 2026: keep it**, as an exception to an earlier decision that is
not implemented yet and that it conflicts with. Since 26 November, a pure
nullary definition *may be evaluated once*. With one value for every use, `g`
would be used twice.

| | Keep it | Refuse it |
| --- | --- | --- |
| The rule | a constant that holds a linear value is evaluated at every reference | a constant holds no linear value |
| Costs | an exception to the 26 November decision | `empty` (`std/txn/core`) and `start` (`std/txn/journal`) become functions of `Unit`, and three tests of `std/txn` change |

Nothing goes wrong today, `empty` is the natural name for a first state, and the later
work on constants only has to leave such ones out.

## Existing code

No file changed verdict: 1,309 programs and scripts in this repository, and 1,859
in the other projects.

## Tests

The conformance cases `lin-equal`, `lin-equal-generic`, `lin-equal-parts` and
`lin-constant-each-use`; twelve more wrong programs in
`tests/sol-checks/ownership.sol`; results in scripts in `statements.sol`, and in the
REPL in `sol-session-functions.sol`; and the unit suite `Diagnostics`.

## Not covered

The first two were closed later the same day
([fields and collections](2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md)).

- **[closed] A type declared without the `1` that has a linear field** is plain data.
  After `W = Type (W (Vector 1 Int)).` a `W` can be used twice, and natively the
  second use ends the program ("not a Vector"). A generic type
  (`W a = Type (W a)`) and a record are as linear as what they hold.
- **[closed] Built-ins that hold elements of any type** copy or lose linear ones:
  `Vector.Lin.get` answers an element and keeps it, `Vector.Lin.dup` copies them,
  and `Vector.Lin.set`, `filter` and `free` lose them. `xs ! i`, the fixed maps
  and the linear hash maps do the same.
- **The value of `main`, and of a statement with no name,** may be linear and is
  dropped. No program in the repository has one.
- **A script marked `# sol:notypes`** has no inferred types, so a result that holds
  a linear value is not seen there.
