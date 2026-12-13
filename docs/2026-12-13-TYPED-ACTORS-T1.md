# One request shape: typed actors, phase T1

13 December 2026. Phase T1 of the [typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md),
after [T0](2026-12-13-TYPED-ACTORS-T0.md). Handles are still `Int`.

Until now a request was either `(me, q)`, answered by a bare `r` (the prelude's
`ask`, `askSure`), or `(me, id, q)`, answered by `(id, r)` (`std/actor`'s `call`).
Now a request carries its caller and an id, and the answer carries the id back.

## What it fixes

- **An answer after a timeout was read as the next request's.** `askSureWithin`
  gave up after its budget, the late bare answer stayed queued, and every later
  request to that service got the answer to the one before. `std/kvlog`,
  `std/store`, `std/journal` and `std/live` asked this way with 10 s budgets, so
  one slow disk write was enough. Late answers are now dropped by their id
  (`tests/std/call.fpr`, "late answer").
- **`std/live` could hold a stalled session for ever.** `writerFinished` gave a
  writer 2 s to stop, but built the limit in microseconds and deadlines have been
  milliseconds since 18 November. A browser that stopped reading kept its
  connection: still open after 10 s before, closed after 2.00 s now (measured with
  `tests/std/livewriterlifetime.fpr`, path `/stuck`).

## What changed

| where | change |
|---|---|
| `core/prelude.fpr` | `ask me a Count`, `ask me a (Put k v)`: the request is a constructor without its last field, a `Reply`. It waits for room, skips answers to earlier requests, and ends the program if the service is gone. `serve self h st`: `h st q` answers inside its arms (`std/typedactor`'s `reply`) and returns the next state. |
| `std/actor` | `call` and its wire are unchanged. New `replySure me (from, id) r` waits for room. `askSure`, `askSureRes` and `askSureWithin` are gone: use `callSure` and `callSureWithin`. |
| `std/actor`, deprecated | `sendAwait`, `awaitFrom`, `sendAwaitUntil`, `awaitFromUntil`, `session`, `sessionCallUntil` |
| `std/kvlog`, `std/store`, `std/journal`, `std/live` | the correlated request. File formats and their APIs are unchanged. A live writer's `Pull` is now a message naming the writer, since its answer arrives among the broadcasts. |
| `examples/service.fpr`, `examples/ideal/service.fpr` | each request's answer has its own type, so the arms for impossible answers are gone |

## Moving a program

- An `ask` or a `serve` handler of the old shape does not compile
  (`cannot unify Reply ...`); nothing hangs at run time.
- `A.askSure*` is an unbound name; the server side becomes `(from, id, q) = receive self`
  and `A.reply (from, id) r`.
- **Not caught:** a server that destructures `(from, q)` and is sent a `call`. The
  mailbox has no type until T2.

## Still on the old shape

`std/mvu` asks its renderer and input services with `(me, q)` and a bare answer.
QOS implements those services, and its timer and UART do the same, so they move
together with QOS. A timeout there retires the whole session, so a late answer is
not misread. The prelude's `ask` and `serve` do not exist in Sol, as before.

## Next

T2 puts types on the builtins. Two answers are needed first, both in the T0 page:
what happens to a request answered twice or by another actor, and where an actor's
message fingerprint is kept.
