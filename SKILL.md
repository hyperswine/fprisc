---
name: fp-risc
description: Write, run, check, debug and package FP-RISC programs (.fpr files, fpr.toml projects, the `fpr` command), and work on the FP-RISC compiler, std library or runtime in the fprisc repo. Use it when the user mentions FP-RISC, fpr, .fpr files, preconditions or measures in FP-RISC, `fpr pkg`, or compiling to RISC-V/ARM64/x86-64 with it. Not for Sol scripts (.sol, `sol`; see sol/SKILL.md), QOS desktop apps (the qos-sdk skill) or hardware descriptions (the hdl skill).
---

# FP-RISC

A strict, statically typed functional language with linear types, checked
preconditions, proved termination (or an explicit `unsafe`), actors, and native
compilers. One binary, `fpr`, holds the compiler, the project tool, the package
manager and Sol (the same language run as scripts). Checked against `main`
(0.19.0-dev) on 9 December 2026.

**Versions.** `fpr` on PATH is usually a release (0.18.0 here). It has no
`Record` or `Refine`: there a record is the bare `Point = { x : Int }.` and a
refinement is `Pos = Type (n : Int | n > 0).`, both refused on `main`. In a
checkout use `./fpr` (`make fpr`).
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

- `Int` is exact (arbitrary size in arithmetic); a decimal literal above
  4611686018427387903 does not parse. `I32`/`I64` wrap. `F64` never mixes with
  `Int`: convert with `F64.ofInt`.
- Every statement in a block binds: discard with `_ = e;`, or chain with `>>`.
- Strings are UTF-8 bytes (`String.len`, `String.at` count bytes); `"{e}"` interpolates, `\{` is a brace.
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
  `std/option` (`Some`/`None`), `std/map`, `std/file` (`F.readText`), `std/program`
  (`P.args`, `P.fail 2 "msg"`), `std/actor`, `std/jsondoc`, `std/test`, `std/ui`,
  `std/live`. Read the module's header comment in `std/` before using it: names
  from other languages (`String.slice`, `List.range`) are Sol's, not native's.
- std answers a `Result` when the outside world fails, and has no twin that stops
  instead (`callOrDie`, `sendOrDie`, `KvLog.put` are gone). To stop on a failure
  write `Result.unwrap (T.callSure me a q)` with `Result = use "std/result"`;
  `Result.context "saving" r` puts a label in front of the reason. Do not write
  `_ = F.writeText ...;` and move on: that throws the failure away.

## Safety: what the checker asks for

- **Recursion** needs a proof or a mark. `loop : (n : Int | measure n) -> Int .`
  is proved when `n` decreases and the body stops at `n <= 0`; otherwise declare
  `loop : unsafe Int -> Int .`. Callers (except `main`) must be marked `unsafe`
  too, or the file starts with `unsafe program.`. Prefer `List.map`/folds.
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

- `std/kvlog`: keys with JSON values in one file. `put`, `tryPutAll` (several, all or none),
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
  proved as written; use `unsafe`, or recurse on the list itself.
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
