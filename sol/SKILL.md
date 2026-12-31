---
name: sol
description: Write, run, debug and extend Sol, the transactional scripting language of the FP-RISC toolchain (the same language and type system as FP-RISC, run on a bytecode VM that ships inside `fpr`). Use it when the user mentions Sol, .sol files, `fpr sol`, `>`/`>!` statements, scripts under tools/, sol/ or machine/ in the fprisc repo, or the Sol VM (sol-vm/Sol/*.hs). Not for compiling FP-RISC to native or RISC-V, except where a library must behave the same on both sides.
---

# Sol

Sol is FP-RISC run as a script: the same parser, type inference, linearity and
safety checks, and the same `std` library, executed by the Sol VM inside `fpr`.
Effects are transactional. Each `>` statement is one transaction over the
filesystem (and deferred commands), committed when the statement ends. A `>!`
statement runs immediately, for work a transaction cannot hold (serial ports,
child processes, streams). This file was refreshed on 1 December 2026; the
fprisc repo's `docs/` (`docs/README.md` indexes them) is the record. The
language itself is in [../SKILL.md](../SKILL.md).

## Running

```bash
./fpr sol script.sol [args]       # from an fprisc checkout (the branch's Sol)
sol script.sol [args]             # an installed toolchain (fprmeta); may be older
./fpr sol --repl                  # one command, one transaction
./fpr sol -e 'print (1 + 2)'      # a snippet in one transaction; it prints only what it prints
./fpr sol --asm script.sol        # bytecode listing
```

- `fpr` acts as Sol when called `sol` or as `fpr sol`. A symlink named `sol`
  pointing at a checkout's `fpr` gives that checkout's Sol; `/opt/homebrew/bin/sol`
  may be an older release (0.17.0 here: no `require`, refined aliases or packages).
- Sol trusts libraries (the safety allow-list, `compiler/Safety.hs`) only under
  the `fpr` binary's home: from a worktree, run that worktree's `./fpr`.
- The repo's Sol checks: `FPR_HOME=$PWD FPR_CHECK_SOL=<dir>/sol <dir>/sol tests/run.sol --jobs 2`,
  with `<dir>/sol` a symlink to the branch's `fpr`.

## Shape of a script

```sol
J = use "std/jsondoc".                 # std modules by name; files by relative path
B = use "../sol/lib/build".

double x = x * 2.                      # top-level definitions end with "."
count : unsafe List a -> Int .         # recursion without a measure is `unsafe`
count xs = case xs of [] -> 0 | x :: rest -> 1 + count rest.

> doc = unwrap (J.parse (readPath "config.json"));   # one transaction
  writePath "out.json" (J.pretty (J.set "n" (J.JNum 3) doc) + "\n").

>! port = unwrap (Serial.open "/dev/cu.usbserial-1" 115200);  # acts now
   (w, p1) = Serial.write (unwrap (Utf8.encode "status\n")) port;
   (seen, p2) = Serial.expect "> " 5000 p1;
   _ = Serial.close p2;
   print (Utf8.decodeReplace (unwrap seen)).
```

- A script with no statements runs a zero-argument `main`; if `main` answers
  an Int, that is the exit status (as native). With statements, only the
  statements run; end with `>! Script.exit (main Unit)` to set a status.
- A statement's value can be named for later statements: `x =\n  > ...`.
- Blocks chain with `;`. Interpolation is `"{expr}"`; a literal brace is `\{`.
- Local functions with block bodies do not parse on one line: lift them to
  top level.
- `List.range a b` includes `b`.
- Strings are UTF-8 bytes on both sides: `String.len`, `String.at`, `String.sub`,
  `String.indexOf` and `String.slice` count bytes; `String.fromCode` makes one byte.
- Floats are `F64`, as native (since 27 Nov 2026): `Int` and `F64` do not mix,
  and mixing is a type error; convert with `F64.ofInt n`, `F64.toInt x`,
  `Num.floor`/`Num.round x`. An unannotated `a + b` or `<` (also on a record
  field) defaults to `Int`: give float helpers a signature. `%` is `Int` only.
  `F64 ^ F64` is within an ulp, and exact for a whole exponent when the power
  is representable. `==` and printing do not reach a float inside a structure
  (a tuple, list or record): compare or print it with `F64.==`/`F64.str`, and
  test a float list for `[]` with a `case`.
- Defining a prelude name (`run`, `write`, `close`, `print`, ...) is an error or
  a confusing type error: pick another name.

## Prefer Result pipelines for sequencing

- **Prefer `|>?` for fallible steps** that pass the same error type through.
  It evaluates the left side once. `Ok x` calls the next function with
  `x`, while `Err e` skips the rest and returns that error. Prefer a named
  function when it fits, or `|>? (fn _ -> nextStep ...)` to discard success.
- Return the chain from helpers. If failure must stop the script, use one
  `unwrap` around the whole chain at the boundary. Replace repeated
  `_ = unwrap ...` and nested `Err e -> Err e` cases this way.
- For validation, return `Ok Unit` or `Err message` and chain the guards.
  Keep later tests inside callbacks so a failed check skips their work.
  Use a plain conditional for a single optional action.
- Use `>>` for ordered, unconditional actions that return `Unit`, such as
  `print "starting" >> print "ready"`. It discards the first result even
  on `Err`. Keep `|>` for ordinary value transformations. Avoid artificial
  `Ok` wrappers for printing, cleanup or other infallible work.
- In a delimited block, a standalone Unit action can precede a binding
  as `action;`. Keep a binding where a bare statement would end a case
  arm, an else branch or a lambda body early. Parenthesize mixed chains
  because `>>`, `|>` and `|>?` share precedence and associate left.
- Keep explicit branches for recovery or different error policies. Close
  streams and release linear resources on every required path, including
  errors. Preserve `>` and `>!` boundaries. An `Err` value alone does
  not abort a transaction.

```sol
J = use "std/jsondoc".
title text = J.parse text |>? J.get "title" |>? J.text.

positive n = if n > 0 then Ok Unit else Err "expected a positive count".
copies n text = positive n |>? (fn _ -> title text).
```

## Transactions and effects

- `>`: reads are snapshots validated at commit; writes (`writePath`,
  `writeBytes`, deferred `Proc.later`/`afterCommit`) land at commit,
  atomically. A panic leaves nothing behind.
- `>!`: immediate operations only make sense here and are refused in `>`:
  `Serial.*`, `Child.*`, `Stream.*`, `Proc.runNow`/`streamNow`/`pipeline`,
  `writeNow`/`appendNow`, `Fs.renameNow`, `Http.request`.
- `print` is immediate in both.

## What a script touches

`fpr sol --effects script.sol` lists, for every function, the kinds of raw I/O
it may reach: `IO.Proc`, `IO.Fs`, `IO.Net`, `IO.Env`, `IO.Clock`, `IO.Console`,
`IO.Serial`, or plain `IO` for what no label describes (`read`, `write`,
streams). They are inferred from direct calls; nothing has to be written.
With `profile sol, effects.` a signature may declare them
(`save : String -> Unit | effect IO.Fs.`) and is refused if it reaches more.
`| effect IO` covers them all. See `docs/2026-12-31-IO-LABELS.md`.

## Checks and packages

- Signatures may carry preconditions and refined aliases, and a body may say
  `_ = require (n > 2) "why";` (see ../SKILL.md). As natively: one proved false is
  refused before anything runs (`half 0`, `1 / 0`), one left undecided is checked
  and panics with the caller's name. (Until 1 December 2026, and in 0.17.0, Sol let a
  provably false precondition run.)
- `use "hdl"` finds an installed package (`fpr pkg add hdl`, in a project) after
  the script's own directory and the toolchain (`sol/lib` included).
- `std/list`'s `parMap`/`parMapReduce` (and `std/vector`'s) run pure callbacks on
  several cores, in order.

## Libraries

- **`std` serves both sides** (one source, `tests/sol-checks/std-shared.sol`):
  `std/jsondoc` (ordered JSON: `parse`, `parseWith (Limits ...)`, `render`,
  `pretty`, `get`, `path`, `set`, `JNum` exact Int, `JReal` text), `std/json`
  (Map model), `std/test` (`Test.run [Test.that .., Test.equal ..]` answers the
  exit status), `std/list`, `std/string`, `std/map`, `std/sortedmap`, `std/option`, `std/order`,
  `std/ui` and `std/view` (render identically).
- **Web pages:** `use "std/live"` serves a `std/live` app from Sol:
  `>! Mvu.run (Live.driver (Live.projected config UI.body ready spec)) (Live.application spec).`
  The same app compiles. `sol/examples/live-counter.sol` is a script,
  `examples/room.fpr` a program that runs both ways (`fpr sol`, `fpr build`).
  Sol lacks `Append`, `Put`, `handlers`, `WithReads`, `WithWrites` and
  `withClientInit`, and draws a page in about 0.1 s. `View.serve` with `sol/lib/ui.sol` is the older
  Sol-only Html driver.
- **Calling a typed API** (one a `std/api` program serves): save its
  `/api/v1/client.fpr`, then `A = use "std/apihttp".` and
  `>! Notes.postNotes me "buy milk" …` with `Ok me` from `A.client url keyFile`
  (docs/2026-12-24-TYPED-WRITE-APIS.md). Sol calls APIs; it does not serve them.
- **A portable program** (`fpr sol app.fpr`) has `std/program`: arguments, name,
  environment, the three streams, exit status. Its `main` may do immediate work;
  a `.sol` script says `>!` for that.
- **`sol/lib`** holds what is Sol-only: `build` (process helpers), `cli`,
  `csv`, `git`, `archive`, `http`, `digest`, `proc`, `ui` (the `View.serve`
  Html), `project` (build and test harness: `observe argv`, `need`, `check`,
  `report`), ... A bare `use "proc"` falls back to `sol/lib`.
- **Built in:** `Bytes` (codecs `u8`..`u64be`, `put*`, `patch`, `crc32`),
  `readBytes`/`writeBytes`, `Hex`, `Sha256`, `Utf8`, `Num` (`sin` ... `log2`,
  `pow`, bit-exact with native), `band`/`bor`/`bxor`, the `BIT*` operations,
  and the linear handles `Serial` (any baud rate) and `Child` (a process on
  pipes: `open`, `write`, `read`, `expect`, `wait`, `kill`).

## Linearity

`Serial`, `Child`, streams and `Vector` are linear: thread each one through
(`(r, h2) = Serial.read 10 100 h`) and consume it exactly once on every path,
failure paths included. That holds for the parameters of a lambda or a local
function too, and `fn x -> (x, x)`, `==` and `!=` take no linear value. Nor can a
statement answer one to a name (`h = >! Serial.open ...`): use it in the
statement that makes it. Close a handle before `error` or `Script.exit`, or
wrap the failure (`fail l code msg = _ = close l; die code msg`). A record or a
type with a linear field is linear too, and must be taken apart whole. Take
linear elements out of a vector with `Vector.Lin.toList`: `get`, `set` and `free`
refuse them, and so does `xs ! i`. A closure may not capture one when
`List.map`/`fold` may call it many times.

## Debugging

- Errors are grouped: `TYPE ERRORS`, `SAFETY`, `LINEARITY`. Fix the first
  group; the next appears after.
- `unsafe` cascades: a function calling an unsafe one needs `: unsafe ...` too.
  Prefer a fold over recursion where it removes the marker.
- `*** SOL PANIC: ... ***` is a runtime failure; `Script.exit n` ends the run.
- For the VM itself: `sol-vm/Sol/` (`Main.hs` statements and transactions,
  `Hal.hs` primitives, `Preamble.hs` types, `Lang.hs` module splicing,
  `Serial.hs` ports and children, `Txn.hs` commit, `Mod.hs` `use`). Large modules are
  being split into directories of the same name. Rebuild with `make fpr`.
