# Typed actors, phase T0: `std/typedactor` (13 December 2026)

Kind: record of work. First phase of the
[typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md) (§6), for 0.24.
The `Int` builtins and `std/actor` are unchanged, so no program and no pinned
hash moves.

## What landed

- **`std/typedactor`** (layer base): `Self q`, `Actor q`, `Me`, `Reply r` and
  `AnyActor`, with starting, sending, receiving and request/reply over them. A
  message or a reply of the wrong type, a receive on an address, two message
  types in one mailbox, and an `Int` used as a handle are type errors. Its
  header has the table of names.
- **Ten casts**, `Handle.toActor`, `Handle.ofActor` and so on, in the native and
  Sol builtin tables. Natively they compile to nothing, as a `Layout`'s `$cast`
  does (`Core.Typed.Layout.isLayoutCast`); in Sol they are the identity. A
  handle is the word `spawn` returns and a `Reply` is `std/actor`'s
  `(caller, id)` pair, so the wire is unchanged.
- **`T.unsafeFromInt` is marked `unsafe`, and so must every caller be.** The
  module is on the safety allow-list, as every std module is, and the list used
  to stop any mark at the library's edge. It still does for a library's own
  recursion; a mark that stands for the caller's word (`Safety.assertedInverses`)
  now passes through.

Where it differs from the proposal:

| Proposal | Here | Why |
|---|---|---|
| `spawn`, `send`, `receive`, `serve`, `ask` | `start`, `tell`, `take`, `serveEach`, `callOrDie` | a module may not reuse a builtin's or prelude function's name while the old ones exist; the proposal's names come with the typed builtins (T2) |
| `Actor.Any` | `AnyActor` | a type of its own, with no constructor |
| `receiveRes`, `receiveFrom` | not wrapped | Sol has no `receiveRes`; `takeFrom` answers `Err` when the sender ends, where `receiveFrom` ends the program |
| `callWithin` waits in the caller | a helper actor makes the call | see below |

## A hole in the proposal: late answers

§4.1 calls the cast in `awaitReply` sound because only `call` makes a `Reply r`.
That covers the answer the caller waits for. It does not cover one that arrives
when nobody waits: it stays in the caller's mailbox, and the caller's next
`receive` reads `(id, r)` as a `q`.

- **After a timeout.** Fixed here: `callWithin` runs the call in a helper actor
  that ends with it, so a late answer goes to an actor that is gone. It costs
  one spawn for each call with a deadline.
- **A request answered twice.** Open. The second answer reaches the mailbox.
- **An answer from an actor the request was passed on to.** Open. The caller
  waits for the actor it called, so it waits on, and the answer is a stray.

The last two need `Reply` to be linear and tied to its receiver (§8, open point
2), or an answer to be told apart from a message at `take`. Decide that before
T2, when the types stop being optional.

Also not caught yet: a `Self` or `Me` used outside its own actor (it ends the
program, as today), a second `withMailbox` at another type, `Int` code sending
to a typed actor, and direct use of the `Handle.to*` casts.

## Checks

- `tests/conformance/typed-actor-*.fpr`: one program that runs every kind of
  call, and six that must be refused. The program prints the same under
  `fpr sol` (run by hand).
- 300,000 calls to an echo actor: 455 to 492 ns a call, against 452 to 453 ns
  for the same program written over `Int` (medians of 11, macOS arm64). The
  ranges of single runs overlap.

## Next

T1 moves `std/actor` and the prelude to the one request envelope. It changes
`std/actor`'s hash, so every pin of it. T2 needs the two open answers above.
