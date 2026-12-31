---
name: fp-risc
description: Write, run, check, debug and package FP-RISC programs (.fpr files, fpr.toml projects, the `fpr` command), and work on the FP-RISC compiler, std library or runtime in the fprisc repo. Use it when the user mentions FP-RISC, fpr, .fpr files, preconditions or measures in FP-RISC, `fpr pkg`, or compiling to RISC-V/ARM64/x86-64 with it. Not for Sol scripts (.sol, `sol`; see sol/SKILL.md), QOS desktop apps (the qos-sdk skill) or hardware descriptions (the hdl skill).
---

# FP-RISC

A strict, statically typed functional language with linear types, checked
preconditions, proved termination (or an explicit `unsafe`), actors, and native
compilers. One binary, `fpr`, holds the compiler, the project tool, the package
manager and Sol (the same language run as scripts). Written against `main`
(0.19.0-dev) on 9 December 2026; the lines on versions and literals
were checked again on 0.25.0-dev on 30 December 2026, the rest was not.

**Versions.** `fpr` on PATH is usually a release (0.24.0 on 30 December
2026); in a checkout use `./fpr` (`make fpr`), which may be ahead of it.
`fpr --version` first when something documented here is "unknown".

## Commands

```sh
fpr run prog.fpr [args]          # build and run (cached); a `profile sol.` file runs on the VM
fpr build prog.fpr -o prog       # a native executable
fpr check prog.fpr               # types and safety, no main needed; lists run-time precondition checks
fpr new demo && cd demo          # project: fpr.toml, src/, tests/
fpr check; fpr test; fpr run -- Ada; fpr build --release; fpr doctor   # inside a project
fpr pkg add hdl                  # a package from github:hyperswine/fpr-registry (builds from main)
fpr compile --system=posix --check-only --editor-json f.fpr /dev/null  # diagnostics as JSON
FPR_PRECOND_NOTES=1 fpr compile --system=posix f.fpr out.s             # every precondition and how it was settled
```

`fpr run` hides compiler notes; use `fpr compile` to see them.

## The language

Every top-level item ends with `.`; a block chains bindings with `;`; comments are `#`.

```
L = use "std/list".                      # a std module; "../x" is relative to this file
Shape = Type (Circle F64 | Rect { w : Int, h : Int }).
Point = Record { x : Int, y : Int }.     # a named record; `Point = { ... }` and `Shape { ... }` are refused
area : Shape -> F64 .                    # a space before the final dot of a signature
area s = case s of
    Circle r -> 3.14 * r * r
  | Rect { w, h } -> F64.ofInt (w * h).
size : Int -> String .
size n | n < 10 = "small".               # guards; clauses must cover every case
size n = "big".
main =
  r = { name = "a", n = 1 };
  r2 = { r | n = 2 };                    # record update
  (q, s) = (7 / 2, 7 % 2);               # floored
  _ = print "{area (Rect { w = 2, h = 3 })} {size 4} {r2.n} {q} {s}";
  print ([1, 2, 3] |> List.map (fn x -> x * x)).
```

- `Int` is exact at any size, in arithmetic and in decimal literals.
  `I32`/`I64` wrap. `F64` never mixes with
  `Int`: convert with `F64.ofInt`.
- Every statement in a block binds: discard with `_ = e;`, or chain with `>>`.
- Strings are UTF-8 bytes. The prelude's `String.len s` and `String.at s i` count bytes;
  `String.at` panics outside the string, while `std/string`'s `get i s` answers `None` instead.
  `"{e}"` interpolates, `\{` is a brace.
- Cases and clauses must be exhaustive. Constructors are declared `Type (A | B Int)`;
  `Tok = Type 1 (Tok Int).` is linear (the `1` follows `Type`).
- Nothing is private. A name with one leading `_` (`_go`, `_Node`) is marked "not
  for use outside its file", by convention only. Mark your own helpers that way,
  and do not call a std module's `M._name`: those may change in any release.
- `toString` is a reserved name. Do not define a `toString : T -> String` unless it
  is the rendering of `T`: the compiler warns, because a later version will call it
  when a `T` is put into a string.
- `List`, `Result` (`Ok`/`Err`) are in the prelude. std modules have their own
  names: `std/list` (`L.sum`, `L.range a b` includes b), `std/string` (`S.trim`),
  `std/option` (`Some`/`None`), `std/map`, `std/sortedmap`, `std/file` (`F.readText`), `std/program`
  (`P.args`, `P.fail 2 "msg"`), `std/actor`, `std/typedactor`, `std/json`, `std/jsondoc`, `std/test`, `std/ui`,
  `std/live`. Read the module's header comment in `std/` before using it. In a native program, import `std/string` and `std/list` to use names such as `String.slice` and `List.range`.
- std answers a `Result` when the outside world fails, and has no twin that stops
  instead (`callOrDie`, `sendOrDie`, `KvLog.put` are gone). Return the failure to the caller where it can handle it. To stop at startup,
  in a test, or on an impossible state, write `Result.unwrap (T.callSure me a q)`
  with `Result = use "std/result".`;
  `Result.context "saving" r` puts a label in front of the reason. Do not write
  `_ = F.writeText ...;` and move on: that throws the failure away.

## Safety: what the checker asks for

- **Recursion** needs a proof or a mark. `loop : (n : Int | measure n) -> Int .`
  is proved when `n` decreases and the body stops at `n <= 0`. Prefer `List.map`/folds,
  recursion on the data itself, or a different measure. Only when termination
  cannot be proved, as in an unbounded server loop, declare
  `loop : unsafe Int -> Int .`. Callers (except `main`) must be marked `unsafe`
  too. Mark individual functions rather than starting the file with
  `unsafe program.`.
- **Linear values** (`Vector`, handles, `T = Type 1 ...`) are used exactly once on
  every path, in a lambda or a local function too. Thread the new value each
  operation returns. A function that repeats or drops what it is given
  (`fn x -> (x, x)`) takes no linear value, and neither do `==` and `!=`. A type
  with a linear field, or a list of linear values, is linear too, without a `1`.
  `Vector.Lin.get`, `set` and `free` refuse a vector of linear elements: take them
  out with `Vector.Lin.toList`.
- **Preconditions** go in signatures:

```
half : (n : Int | n > 0) -> Int .
at : unsafe (i : Int | i >= 0 and i < len xs) -> (xs : List Int) -> Int .
Pos = Refine (n : Int | n > 0).          # a refined alias: parameters, results, constructor fields
dbl : Pos -> Int .
```

  Each call is proved, refused when provably false (`half 0`), or given one
  run-time check that blames the caller. Predicates may name other parameters and
  `len` of a List or String. In a body, `_ = require (n > 2) "why";` does the same
  and is a fact afterwards; `require` is a reserved name. The prover handles
  differences (`i + 1 <= n`), guards, `case` arms and length binds, not
  multiplication. A refined alias as a `Record` field is refused: use a constructor
  field (`Account = Type (Account String Pos).`).

## Don't / write instead

These are patterns found across the FP-RISC apps; counts and examples are in the
[overused-features report](docs/2026-12-31-APPS-OVERUSED-FEATURES.md).
Below, each module is imported under its own name, for example
`List = use "std/list".`, `String = use "std/string".`,
`SortedMap = use "std/sortedmap".` and `Order = use "std/order".`.
The data comes last in std calls.

### Collections and loops

- **Don't** index a list repeatedly in a loop (`L.get i xs`, `xs ! i`) or update it
  by position (`L.setAt i x xs`).
  **Write** a linear `Vector 1 a` for a single owner, built with `Vector.Lin.fromList xs`:
  `(x, v1) = Vector.Lin.get i v`, then `Vector.Lin.set i y v1`.
  For shared reads, use a persistent `Vector a` (`Vector.Lin.freeze` makes one)
  and `std/vector`'s `get i v`, which answers `None` outside it.
  For a sequential pass, use `List.indexedMap` or a fold instead.
  **Fine:** one or two lookups, or a very short list.

- **Don't** search an association list by key with `L.find (fn s -> s.id == id) xs`,
  especially inside a loop.
  **Write** an index once: `SortedMap.fromList Order.string pairs`, then
  `SortedMap.get id index`. Use `std/map` (`Map.insert key value Map.strings`)
  for hashed lookup.
  **Fine:** a few lookups in a small constant table.

- **Don't** use `L.member` on a growing set or `L.unique` on a large list.
  `L.unique` is quadratic.
  **Write** a `SortedMap` used as a set:
  `seen = List.fold (fn m x -> SortedMap.insert x Unit m) SortedMap.strings xs`,
  then `SortedMap.member x seen` and `SortedMap.remove x seen`.
  `SortedMap.keys seen` gives the distinct elements in key order.
  **Fine:** small literal sets, or deduplicating a small list while keeping its order.

- **Don't** rebuild a whole map at every step when only a few entries change.
  **Write** a map that is built once and carried through the steps.
  Change one entry with `SortedMap.alter key (fn old -> ...) m`; combine two maps
  with `SortedMap.union a b` (`a` wins on shared keys).
  **Fine:** a one-off index, or a step that really replaces most of the data.

- **Don't** write recursion over a list to transform, filter or accumulate it.
  **Write** a std pipeline: `List.map`, `List.filterMap`, `List.fold`, `List.sum`.
  Fusion sees standard library pipelines, not hand-written recursion.

  ```
  # Don't
  doubles xs = case xs of Nil -> Nil | x :: rest -> (x * 2) :: doubles rest.
  # Write
  doubles xs = List.map (fn x -> x * 2) xs.
  ```

  **Fine:** tree walks, unusual parsers, and traversals with several lists or
  early exits that the combinators cannot express.

- **Don't** recurse with a manual index, or build `L.range 0 (n - 1)` just to walk it.
  **Write** `List.indexedMap (fn i x -> ...) xs` when walking a list,
  `List.foldRange (fn acc i -> ...) init a b` or `List.mapRange f a b` when only
  the index matters, and `String.codes s` for the bytes of a string.
  Both endpoints are inclusive, so iterate `0` to `n - 1` for `n` items.
  **Fine:** a range that is itself the data you need, binary search, and heap walks.

- **Don't** add a one-line wrapper or copy a helper that duplicates std.
  **Write** the direct call, such as `List.length`, `List.reverse`, `String.lines`,
  `String.startsWith prefix s` or `Encoding.hex`. Check the std module first.
  **Fine:** a wrapper that adds a domain rule, validation or a fixed argument.

- **Don't** append one element at a time in a loop (`acc + [x]`). Each append
  copies `acc`.
  **Write** `x :: acc` and reverse once at the end:
  `List.reverse (List.fold (fn acc x -> if x > 0 then x :: acc else acc) [] xs)`.
  To produce several elements from each input, use `List.concatMap f xs`.
  **Fine:** a single append outside a loop.

### Data and errors

- **Don't** represent status, kind, mode or role as strings (`status == "ready"`).
  **Write** a variant, `Role = Type (Reader | Writer | Admin).`, and decode
  external text once at the boundary. Reject unknown values there.
  For a JSON document, use `Json.decode @Role.codec text`.
  **Fine:** open-ended names, and encoding or decoding at the boundary of an
  external format.

- **Don't** use `Int` as a flag (`dead == 1`) or as a code explained only in a
  comment, and don't return `-1`, `0` or `""` to mean missing.
  **Write** `Bool`, a `Type` variant, or `Option`.
  **Fine:** preserve numeric encodings in save and wire codecs, and in compact
  hardware or simulation arrays, converting at the boundary.

- **Don't** call `error`, or write `Err e -> error ...`, for external input or IO.
  The prelude's `parseInt` and `fileRead` panic on failure.
  **Write** a function that returns `Result` or `Option`, using
  `String.toInt` and `File.readText` (`File = use "std/file".`).
  Chain and combine with `Result.andThen`, `Result.mapError` and `Result.collect`
  (`Result = use "std/result".`). Use `String.get i s` for a byte position that
  comes from input.

  ```
  # Don't
  loadPort path = parseInt (fileRead path).
  # Write
  loadPort : String -> Result Int String .
  loadPort path = File.readText path |> Result.andThen String.toInt |> Result.mapError (fn e -> "{path}: {e}").
  ```

  **Fine:** stopping at startup, in tests, or on an impossible internal state.
  To stop on a `Result`, say so with `Result.unwrap`.

- **Don't** pass long primitive tuples across modules, such as
  `(String, String, Int, Bool)`.
  **Write** a named record:
  `Session = Record { id : String, user : String, expires : Int, active : Bool }.`
  **Fine:** local pairs, coordinates and colours.

- **Don't** build JSON or read structured data by joining and splitting text by hand.
  **Write** `std/json` (`Json = use "std/json".`), which escapes the values:
  `Json.render (Json.object [("file", Json.Text name)])`, and read with
  `Json.parse text`. For typed data use `Json.encode`/`Json.decode`, or
  `Wire.pickle`/`Wire.unpickle` from `std/wire`.
  **Fine:** formats dictated by an external protocol, and compatibility readers
  for legacy saves.

- **Don't** repeat string concatenation in a loop
  (`acc + piece` or `String.cat acc piece`).
  **Write** `String.join ", " parts` or `String.concat parts`, which allocate once.
  **Fine:** joining a few fixed pieces, or interpolating a single message.

### Safety and waiting

- **Don't** mark finite recursion `unsafe`, or mark a whole file with
  `unsafe program.`, `unsafe module.` or `unsafe base.`.
  **Write** a standard loop, recurse on the structure of the data, or declare a
  termination measure:

  ```
  # Don't
  countdown : unsafe Int -> Int .
  # Write
  countdown : (n : Int | measure n) -> Int .
  countdown n = if n <= 0 then 0 else 1 + countdown (n - 1).
  ```

  If some code still needs `unsafe`, mark only that function and the callers
  that need it.
  **Fine:** truly unbounded loops, such as server and receive loops, and FFI.

- **Don't** state an input requirement only in a comment
  (`# clkDiv must be >= 2`).
  **Write** a precondition, `clock : (clkDiv : Int | clkDiv >= 2) -> Int .`, or a
  named refinement, `Divisor = Refine (n : Int | n >= 2).`.
  **Fine:** comments that explain why a requirement exists, or requirements the
  checker cannot express.

- **Don't** sleep and retry in a loop while waiting for IO.
  **Write** a wait on `std/poller` (`Poller = use "std/poller".`). Start one
  with `Poller.start Unit`, then `Poller.awaitResult fd p` to wait for a read
  or `Poller.awaitWritable fd p` to wait to write; both return a `Result`.
  For a message with a timeout, use `Clock.receiveWithin ms self`
  (`Clock = use "std/clock".`).
  **Fine:** frame pacing, periodic jobs, and firmware that polls hardware.

### These are fine as they are

- Persistent `Vector` for snapshots that several readers share.
- Actors (`std/typedactor`) for concurrent state; use plain functions for pure work.
- `Proc.run` and `Proc.spawn` (`std/proc`) for real external tools, such as media
  and archive programs.
- Environment reads at startup, stored in a configuration value and passed on.
## Actors

```
T = use "std/typedactor".
W = Type (Add Int | Get (Reply Int)).
step : Int -> W -> Int .
step total w = case w of
    Add n -> total + n
  | Get to -> _ = T.reply to total; total.
main =
  a = T.start (fn self -> T.serveEach self step 0);
  _ = T.tell a (Add 2);
  print "{T.call (T.current Unit) a Get}".        # Ok 2
```

`spawn`/`T.start` answers an `Actor q` (an address) and gives the body a `Self q`
(its own mailbox), where `q` is the one message type it takes. A request carries a
`Reply r`; `T.call` fills it in and answers `Err` when the peer dies. To take
messages in `main`: `T.withMailbox (fn self -> ... T.address self ...)`. A `Self` is
not sent; its address is. A `Reply` is answered exactly once on every path; give
one up with `T.unanswered to`. A handle that lost its type: `T.register
@Query.mailbox a`, then `T.check @Query.mailbox who`. Values are copied between actors.
`L.parMap f xs` and `L.parMapReduce` run pure callbacks in parallel, in order.

## Pages and HTTP APIs

`std/live` serves a page from an MVU app; `examples/room.fpr` is one, and also runs in Sol.
`std/api` answers typed requests beside it; `examples/notes.fpr` has both
(docs/2026-12-24-TYPED-WRITE-APIS.md):

- An endpoint is data: `Api.read path about input @Answer.codec f`, `Api.write …` with inputs
  `Api.query`, `capture`, `body`, joined with `pair`. `@T.codec` reads, writes and describes
  a `T` of `Int`, `String`, `Bool`, lists, tuples, records, sum types and refined aliases;
  no `Option`.
- A write's function is pure: `Api.Done messages answer` or `Api.Refuse status why`. The
  caller signs with an Ed25519 key.
- The program serves its own reference, OpenAPI 3.1 and `client.fpr`, a typed client.
- `@f.cost` is the proved cost of function `f` as text (`work`, `alloc`, `status`, `assumes`).

## State that survives a crash

- `std/kvlog`: keys with JSON values in one file. `tryPut`, `tryPutAll` (several, all or none),
  `toDevice` (also after a loss of power).
- `std/txn/durable`: the same, when a change goes with something done outside the program (a
  payment, a mail). `D.step` for what can be undone, `D.finishAfter` for the one command that
  cannot, `D.defer` for work after the commit; `D.settle` does what is owed, after a crash too.
  `examples/bookings.fpr`; docs/2026-12-24-DURABLE-TRANSACTIONS.md.

## Packages

`fpr pkg add NAME[@VERSION]` writes `fpr-pkg.lock` (commit it) and `.fpr/deps/`
(ignored). `use "hdl"` is a package's entry, `use "hdl/components/alu"` a module in
it. `use` looks beside the importer, then in the toolchain, then in packages. To
publish: `fpr pkg pack NAME VERSION ENTRY.fpr --out=../fpr-registry`, then commit and
push that clone. `fpr.lock` is something else (pins of committed versions).

## Reading errors

Groups come in order: parse, `TYPE ERRORS`, `SAFETY`, `LINEARITY`, `PRECONDITION`.
Fix the first group and rerun.

- *unexpected ... expecting operator* near the next line: a missing `.` or `;`.
- *is unsafe (recursive) but has no explicit signature*: add a measure or `unsafe`.
- *call ... has arguments outside the linear fragment*: the measure cannot be
  proved as written; recurse on the list itself or use a std loop. Use `unsafe`
  only if termination cannot be proved.
- *unbound name: X.y*: the module is not `use`d, or the function has another name.
- *cannot unify F64 with Int*: convert one side.
- `*** FPRISC PANIC ... precondition violated ... (in f)`: `f` is the caller to fix.

## Working on the compiler (fprisc repo)

```sh
make fpr                                  # ./fpr, -O1
make unit-tests UNIT=Preconditions        # one Haskell suite; without UNIT, all 62
mkdir -p /tmp/s && ln -sf $PWD/fpr /tmp/s/sol
FPR_CHECK_SOL=/tmp/s/sol ./fpr sol tests/run.sol --jobs 6           # Sol checks
FPR_CHECK_SOL=/tmp/s/sol ./fpr sol tests/run.sol --only conformance
```

- Layout: `compiler/` (frontend, checkers, native backends), `sol-vm/` (Sol, projects,
  `fpr pkg`), `core/prelude.fpr`, `std/`, `runtime/` (C), `machine/`, `tests/`.
- Conformance cases are `tests/conformance/NAME.fpr` with `.expected`, `.exit` or
  `.refused` beside them. New Sol checks are listed in `tests/sol-checks.tsv`.
- Known red on macOS: `compile-budget` (hello +23.5%, std-live +13.1%
  on 9 December; the baseline is recorded on CI's x86-64). Under heavy load checks die with
  `exit -9`; rerun with `--jobs 1 --only NAME` before believing them.
- Build scripts are Sol only: no Bash or Python in the tree.
- `docs/` is chronological: new pages are `docs/YYYY-MM-DD-NAME.md` with one line
  in `docs/README.md`, which also lists the living registers (bounds, profiles,
  std). Old pages may be under `docs/archive/`. Check a claim against the code.
- Use a worktree: other sessions often have work in the main checkout.
