# Linear parameters of lambdas and local functions

Implemented 23 December 2026. Closes the defect recorded that day in
[v1.0 semantics §10](2026-11-26-V1-SEMANTICS.md#linear-values), and two items
that [callable ownership](2026-11-09-CALLABLE-OWNERSHIP.md#not-covered) left
open.

## The gap

A definition had to use a linear parameter exactly once. A lambda or a local
function did not: its parameters had no shape, so the checker took them for
plain data.

```
main =
  put w = free w + free w;        # accepted
  print (put (Box 3)).
```

Natively, using a freed vector ends the program ("not a Vector"). In Sol, two
updates of one vector both show the last one. What such a function gave back was
lost as well: `w = (fn n -> Box n) 1` could be used twice.

Three more ways round the rule turned up with it, and are closed too:

- **What a function asks was lost with the function.** Kept in a constant
  record, list or data type, or given back by a call, it took anything. So did
  one that reached its argument through another function (`app twice hold`).
- **What a function makes was lost with it.** `mk k = b = Box k; fn n -> free b + n`
  makes a box for the closure it gives back. `e = mk 1; e 1 + e 2` was refused,
  but `reuse mk` was accepted, where `reuse f = e = f 1; e 1 + e 2`.
- **Natively, a `Vector 1` built with a layout of its own was plain data**: one
  of floats, or one built by a function for any element type.
  `v = Vector.Lin.fromList [1.5]; free v; free v` passed the check and ended the
  program. Sol refused it.

## The rule

Every function uses a linear parameter exactly once, whether it is a definition,
a local function or a lambda, and a call's result is linear if its type is.

| Refused now | Because |
| --- | --- |
| `put w = free w + free w;` | a local function uses it twice |
| `List.map (fn _ -> 1) boxes` | a lambda loses each value |
| `pick w n \| n > 0 = free w; pick w n = n;` | a later clause does not use it |
| `dup x = (x, x); dup (Box 3)` | `dup` takes a value of any type, but not a linear one |
| `both xs = List.map (fn x -> (x, x)) xs; both boxes` | the same, through a lambda inside a definition |
| `r = { mk = fn n -> Box n }; w = r.mk 1; free w + free w` | a function from a field answers a linear value |
| `f = put2 (Box 3); f 1 + f 2` | a partial application of a local function holds the box |
| `f = (fn h -> h t) at; f 0 + f 1` | `f` is a function that holds `t` |
| `twice { on = fn n -> free t + n }`, where `twice` calls `h.on` twice | a named record type (`Record { on : Int -> Int }`) says what its field is, like one written out |
| `List.map print boxes` | a primitive passed as a function; the direct call was refused already |
| `ops.dup (Box 3)`, after `ops = { dup = fn x -> (x, x) }.` | a function asks the same wherever it is kept |
| `o = mk 1; o.lose (Box 3)`, after `mk n = { lose = fn x -> n }.` | and when a call gave it back |
| `twice (s : Eat) x = s.eat x + s.eat x`, given `Boxes` | a function that takes a structure is checked as it is written |
| `app twice (fn n -> free b + n)` | `twice` calls a function that holds `b` twice, though `app` is the one given it |
| `(h, k) = o.tag (fn n -> free b + n); h 1 + h k`, after `mkOps k = { tag = fn f -> (f, k) }.` | what a given function hands on holds what it was given |
| `reuse mk`, where `reuse f = e = f 1; e 1 + e 2` | each closure that `mk` gives back holds a box it made |
| `v = Vector.Lin.fromList [1.5]; free v; free v` | a `Vector 1` of floats is linear like any other |

A function that takes any type and uses its argument once still takes a linear
value: `same x = x`, `compose g h x = g (h x)`. A function that makes a linear
value may be called any number of times, and each closure it gives back once:
`both mk`, where `both f = f 1 2 + f 3 4`.

Messages name the variable or the function:

```
linear variable 'w' used 2 time(s), expected exactly 1
'dup' duplicates or discards its argument, so it cannot take an owned value there
a function in 'ops' duplicates or discards its argument, so it cannot take an owned value there
'reuse' may call what its function argument #1 gives back more than once (or never), so it cannot take a function that gives back a single-use closure there
```

## How the checker knows

**What a function is.** The shape of a function value (`Ownership.Shape.LFn`)
says what it holds, what it takes, what it gives back, and, where its body has
been read, what it asks of its type variables (`Demand`). A parameter or a field
of function type has no body to read, so it may call a function it is given any
number of times. Shapes used to hold only the owners of a closure.

**What inference records.** The linearity check runs on source syntax, which has
no types for a lambda's parameters. Inference keeps three things for it
(`Ownership.Shape.Uses`): the type of each lambda and local function, of each use
of a generic name, and of each definition. A lambda is found again by the source
mark on its body (`Frontend.Traverse.functionKey`), so every lambda body wears a
mark. Two more things follow from that mark: a type error inside a lambda now
points at the lambda's body instead of the statement around it, and module hashes
do not move, since they are taken without marks.

**Where a demand is met.** Calling a function binds its variables to the
arguments' shapes and checks what it asks of them. Passing a function on, or
giving it too few arguments, checks it at its type there. A demand on a type
variable of an enclosing definition becomes a demand of that definition, and so
reaches its callers.

**Functions handed on.** `app g x = g x` says only by its type that `g` is called
with `x`: one type variable stands for what `g` takes and for `x`. Where a call
binds a variable to both, what the first function asks of its parameter is asked
of the second (`applyKnown`), through as many functions as there are between
them. `app twice` alone keeps what `twice` asks for the argument still to come.
A function that is given twice in one call (`pairUp same hold same plain`) is two
functions there, each called with its own arguments.

**Functions in a result.** What a function inside a definition's result asks is
recorded with the definition, under the place it has there (`->0@=1`), and is
asked wherever a call or a constant of that definition is used (`globalShape`).

**What a function makes.** A closure's type does not say that it holds a value
which the function around it made. That is a variable of its own, beside the one
for what the function itself holds (`madeOf`). `reuse f` asks that what `f` makes
be unrestricted; `both f`, which calls each closure once, does not.

**One name used twice in a statement.** Inference records a use under the source
mark it stands in, and a statement has one mark for all of it. Where the types of
those uses differ and the check depends on one, the definition is checked again
with its uses numbered in reading order, which is the order inference records
them in (`Frontend.Traverse.tellApart`). This also accepts some correct programs
that were refused before: after `(r, m) = (same to, same n)`, with a `Reply` in
`to`, `m` was taken to be the `Reply` as well.

**The program that is checked** is the one inference typed. The native compiler
used to check a later one, in which each function that takes a structure had been
copied for each structure it is given; the copies had no types on record.

**Vector builders.** Inference gives `Vector.Lin.fromList` and `Vector.Lin.map` a
layout where they need one, under another name (`fromListAs`). The check reads
that as the builder it was (`written`); before, it knew no type for it.

**Primitives** have no body either. What `str`, `print`, `drop`, `send`,
`sendFrozen`, `keep` and `Sys.loop` ask is listed in the same form. (Since then
[every primitive is](2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md), in
`Ownership/Primitives.hs`.)

**Cost.** Demands are solved to a fixpoint. Each round used to check every
definition again: 20 rounds over 3,168 definitions for `examples/pos1.fpr`. A
definition is now checked again only when one that it uses asks for more. Bytes
allocated by `--check-only`:

| Program | Before this change | After |
| --- | ---: | ---: |
| `tests/hello.fpr` | 573,059,856 | 578,673,336 (+1.0%) |
| `examples/logbook.fpr` | 10,682,070,488 | 10,494,521,136 (-1.8%) |
| `examples/pos1.fpr` | 15,388,335,048 | 14,813,141,408 (-3.7%) |

A whole compile of `examples/pos1.fpr` allocates 0.7% less. Ten programs, that one
included, compile to the same code as before.

## Code that relied on the gap

- **`ask`** (both preludes) sent one request again and again inside a loop. It
  now takes it out of its request type once, with `Handle.message`, as
  `std/actor` does.
- **The parallel collections' worker** (`parMapReply`) sent a result that may be
  a vector with `send`. It moves it with `sendLinear`.
- **`tests/boards/qlink-hello.sol`** took a tuple with a serial port apart and
  then returned the tuple as well.

No other program in the repository changed verdict.

## Tests

The conformance cases `lin-*` and `reply-same-name`, and 89 wrong programs in
`tests/sol-checks/ownership.sol`, run natively and in Sol. The unit suite
`Diagnostics` compares the recorded order of uses with a copy of the program in
which each use has a name of its own, for each kind of expression.

Random programs found most of what is described above from *Functions handed on* to
*One name used twice in a statement*. A generator made well-typed programs of
closures, partial applications, records, lists and structures of functions, local
functions and makers. A model in the generator ran each one and counted how often
each linear value was used. Of 6,539 programs the check refused each wrong one, and all
but five of the right ones passed. Those five break another rule: a local function
may not capture a linear value (four), and a record that holds one is taken apart
whole (one). 700 of the programs were checked in Sol too, with the same verdicts.

## Not covered

- **[closed] `==` and `!=`** accepted linear values and released neither. Since
  later the same day they refuse them
  ([comparison, statement results and constants](2026-12-23-LINEAR-COMPARISON-AND-RESULTS.md)).
- **A linear value in a top-level constant** can be used from any number of
  places. Each use makes a new one, so this is not a defect. It was decided to keep
  it; the same page has the reasons.
- **A function type in a constructor's field** still cannot hold a single-use
  closure, for a linear type too.
- **A path that ends in `error`** owes nothing.

Two limits go the other way and refuse correct programs.

**A function known only by its type** may call what it is given any number of
times, or never. That is a parameter, a lambda's too, or a constructor's field:

```
once f = f 1.
outer g = b = Box 3; g (fn n -> free b + n).
main = print (outer once).                   # refused, though `once` calls it once
```

It can take the linear value itself: with `outer g = g (Box 3)`, `outer free` is
accepted and `outer (fn b -> 0)` is refused.

**One type variable for several functions.** Where a declared type has that, what
one of them asks holds for all:

```
ops : { both : a -> (a, a), move : a -> a } .
ops = { both = fn x -> (x, x), move = fn x -> x }.
main = print (free (ops.move (Box 3))).      # refused because of `both`
```

The same holds for a structure passed to a function that uses only some of it.
Without the signature each function has a variable of its own, and `ops.move`
takes the box.
