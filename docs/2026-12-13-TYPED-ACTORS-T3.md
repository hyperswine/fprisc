# Typed actor handles are the default: typed actors, phase T3

Kind: record of work, and how to move a program. Design:
[typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md). Before it:
[T2](2026-12-13-TYPED-ACTORS-T2.md).

`spawn` answers an `Actor q` and gives its body a `Self q`, in every program,
for `fpr` and for Sol. **This breaks programs that call a handle `Int`.**
`FPR_UNTYPED_ACTORS=1` in the environment accepts them for one release.
`FPR_TYPED_ACTORS`, T2's switch, is gone.

**Since the same day, [T4](2026-12-13-TYPED-ACTORS-T4.md):** that variable is gone
before any release had it, every std module is typed, and a request is answered
exactly once.

## Moving a program

| before | after |
|---|---|
| `main = me = myself 0; ... receive me ...` | `main = T.withMailbox (fn self -> me = T.address self; ... receive self ...).` |
| `me = myself 0`, only to call a service | `me = T.current Unit` (a `Me`) |
| `worker : Int -> Unit` as the body of a `spawn` | `worker : Self Job -> Unit` |
| a handle kept or passed, `Int` | `Actor Job`; `AnyActor` (`T.any a`) when only compared or stopped |
| `send a (me, Get)`, then `receiveFrom me a` | `Get` gets a last field `Reply r`; `T.call me a Get`; the actor does `T.reply to v` |
| one actor told two kinds of thing | one sum type with a constructor for each |
| `a == b` on handles of different types | `T.same (T.any a) (T.any b)` |

`T = use "std/typedactor"`. Two things surprised us while moving the tree:

- One mailbox has one message type. A wait for another type inside the same
  actor is a nested `T.withMailbox (fn other -> ...)`, and it is right only where
  no message of the first type can arrive meanwhile.
- In `tests/` itself the import is `"../std/typedactor"`: `tests/std/typedactor.fpr`
  exists and `use` looks beside the importer first.

Type errors that look like the old style are followed, once, by a note that says
this and names the variable.

**Pinned std modules.** A project that pins a std module from before T1 or T2 gets
that source, with `Int` in it, and it is checked as a program is. Repin with the
compiler move, or set the variable meanwhile. QOS and the app repositories have
not been moved.

## What is refused now

Each has a program in `tests/conformance/` (`typed-actor-*`, and the two others
named), with its message checked; `tests/sol-checks/typed-handles.sol` checks the
main ones again for Sol and against the `Int` table.

- a message or a reply of the wrong type; two message types in one body
- receiving on an `Actor`, which is an address, or sending to a bare `Int`
- **a `Self` in a message** (new): `send`, `spawn`, `receive` and every function
  built on them refuse a message type that holds a `Self`, directly or inside a
  user's own type. Send the address, `T.address self`.
- **a received linear value used twice** (new): a `Vector` taken from a
  `Self (Vector 1 Int)` is owned like any other. Before, the receiver's type said
  nothing and neither did the linearity check.
- **a type of your own called `Actor`, `Self` or `Reply` with a parameter** (new).
  The parameter of those three is not a value they hold, so the address of an
  actor that takes a `Vector` is copied freely; a user type that borrowed the name
  would lose its own linearity check. Without a parameter the names are free.

`receiveRes`'s type was wrong in T2. It waits for a message that is a `Result`
and answers it as it came: `Self (Result a b) -> Result a b`.

A Sol script may define a name the builtins have. The first version gave such a
script's own `send` the builtin's type; the `EffectsCheck` unit test caught it, and
a script's own definitions now keep theirs.

## What is not caught

- **A `Self` captured by a function another actor runs.** A function's type does
  not say what it captured. Receiving on it still ends the program with a message.
- A request answered twice, or by an actor it was passed on to (T0's list). This
  needs the owner's decision on a linear `Reply` before T4.
- `std/actor`, `clock`, `mvu`, `readiness` and `supervisor` still say `Int`
  (`intHandleModules` in `compiler/Infer/Handles.hs`, each with its reason).

## What moved, and what did not

Examples, tests, benches and the ESP-IDF examples are typed. The ESP-IDF and
board programs, and the live camera test, are type-checked only: no hardware run
was made. `tests/deepsend`, `pingpong`, `base/veclimits` and `base/vecwide` did not
build before this and do now.

Left on `Int` on purpose: `tools/pi-fixtures/` and `tools/pi-scheduler.fpr.in`,
whose build sets the variable; `docs/perf/` and `bench/`, which record what was
measured; `tests/edge/probes.json`, which nothing runs.
`tests/gateway_lifetime.fpr`, `tests/i64.fpr` and checking some of
`examples/printer-dashboard/`'s modules on their own failed before for other reasons
and still do.

The editor's hovers (`lsp/server/builtins.json`) show the typed signatures;
`lsp/tools/mkbuiltins.js` reads them from the compiler's table.
