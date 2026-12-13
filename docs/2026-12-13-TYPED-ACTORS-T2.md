# The builtins take typed handles: typed actors, phase T2

13 December 2026. Phase T2 of the [typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md),
after [T1](2026-12-13-TYPED-ACTORS-T1.md). Off by default.

(Since [T3](2026-12-13-TYPED-ACTORS-T3.md), later the same day, this is the default and
the flag below is gone.)

With `FPR_TYPED_ACTORS=1`, `spawn` answers an `Actor q` and gives its body a
`Self q`, `send` takes an `Actor q`, `receive` a `Self q`, and `myself Unit` is a
`Me`. A message of the wrong type, a bare `Int` where a handle is meant, and a
receive on another actor's mailbox do not compile. Handles are the same words as
before, so only types change and the flag costs nothing at run time.

## How it works

- `compiler/Infer/Handles.hs` holds the typed signatures. They apply to every
  definition except the prelude's and those of the modules in
  `intHandleModules`.
- `core/typed-handles.fpr` replaces the prelude's `ask` and `serve` under the flag.
- The flag is part of the build cache key and of `fpr check`'s: a pass
  remembered without it is not reused with it.
- Sol keeps the `Int` table: the flag does nothing there yet.

## The census

All 80 std modules compile under the flag. Six still say `Int`:

| module | why |
|---|---|
| `actor` | it is the `Int` API; goes in T4 |
| `typedactor` | the casts between the two live here |
| `clock` | `receiveWithin` takes the caller's handle. `T.takeUntil` replaces it |
| `supervisor` | a child is `Int -> Unit` and `lookup` answers an `Int`, both public; one list holds children with different messages |
| `readiness` | a registration gets two answers, admitted and then done, and a `Reply` is one answer |
| `mvu` | its renderer and input services answer without an id. QOS implements them, so they move together |

No std module uses `unsafeFromInt`. The last three need a design, not just edits.

`job`, `journal`, `kvlog`, `live`, `poller`, `store`, `task`, `termapp` and
`transport` were rewritten over `std/typedactor`; `tcp` needed nothing. One source
compiles under both tables.

## What changed for programs, flag on or off

- **A late answer no longer reaches the caller's mailbox.** T1 made the next
  request skip it, but a `receive` in between could still take it for a message.
  `kvlog`, `store`, `journal` and `live` now wait through a helper actor.
- **`T.callWithin` keeps order.** The caller sends the request itself, so it stays
  behind what the caller told that actor before. In T0 the helper sent it, and a
  `kvlog` `sync` could have overtaken an earlier `post`.
- **`T.callWithin` cannot hang on a full mailbox.** The helper used to wait for
  room in a mailbox its caller was not reading. Now the caller hears
  `Err "mailbox full (outcome unknown)"`.
- **A live app whose `update` crashes now ends with an error**, so a supervisor can
  start it again. It used to keep accepting connections and answer none of them.
- `Live.serve` and its variants are typed to answer a `String`, which is what they
  always did. `Live.pageOf` is gone; use `Live.document`.
- The messages of `kvlog`, `store`, `journal`, `poller` and `live` changed shape.
  A program that spoke to their actors directly must use their functions.

New in `std/typedactor`: `callEachWithin` (one request to many actors), `aside`
(run a function in its own actor and wait), `awaitEnd`, `alive`, `replySure`,
`tellSureUntil`, `takeFromNow`, `anyMe`, `pauseHere`, `tidy`, `tidyHere`.

## Cost

Default table, nanoseconds per call on an M-series Mac, three runs each:

| | before | now |
|---|---|---|
| `KV.put` | 5560 to 6290 | 6000 to 6860 |
| `KV.get` | 2320 to 2390 | 2390 to 2860 |
| `KV.keys`, 100 keys | 12120 to 12270 | 6610 to 7040 |
| `Store.put` | 17250 to 17270 | 17310 to 17760 |
| `Store.search`, 5000 rows | 601000 to 626000 | 303000 to 414000 |
| `Task.map`, 100 inputs | 628000 to 629000 | 643000 to 690000 |

The helper costs a few hundred nanoseconds a call. It passes the answer on without
copying it, which is why large answers are faster than before.

## Checked by

`tests/sol-checks/typed-handles.sol` (std under the flag, four programs with the
same output under both tables, three refusals, the census) and
`tests/std/typedactor.fpr`.

## Next

T3 moves the examples and tests and turns the flag on by default. Under the flag,
two examples (`service`, `swarm`) and 12 of the 13 programs in `tests/std` and
`tests/conformance` that use the actor builtins do not compile yet. Still open, from T0: a request answered twice, or by an
actor it was passed on to, and where a mailbox's fingerprint is kept (T4).
