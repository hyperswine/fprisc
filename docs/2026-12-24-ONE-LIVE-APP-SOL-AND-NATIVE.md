# One Live app, run by Sol or compiled

Implemented 24 December 2026: open point 6 of the
[unified MVU drivers proposal](2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md) §8. It
replaces what [Sol serves std/view pages](2026-11-27-SOL-VIEW-DRIVER.md) and
[Sol serves whole std/live apps](2026-11-27-SOL-LIVE-APP.md) describe.

```
fpr sol examples/room.fpr        # from source, at once
fpr build examples/room.fpr      # compiled
```

The file is the same, and so is what a browser sees. The app is a `std/live` app
as before: `Mvu.run (Live.driver …) (Live.application spec)`.

## What an app can rely on

| | |
| --- | --- |
| Events, sessions, routes, titles, statuses | as compiled |
| `After` `Run` `Latest` `Cancel` `Navigate` `Visit` `Emit` `Quit` `WriteFile` `Now` `Took`, `http`, `setClient` | as compiled |
| `Every`, `SyncClientState` | as compiled |
| Durable fields (`field`, `custom`, `each`, both policies) | as compiled |
| The store and its journal | the same file: either server goes on from what the other left |
| `Live.replay` | as compiled |
| `Append`, `Put`, `WithReads`, `WithWrites`, `withClientInit`, `durableOpen`…, `handlers` | not in Sol: the program is refused, by name |
| `watch`, `rebuild`, `restart` | must be empty: start the script again |

**Differences that remain**

- **Speed.** A turn draws every open page in the interpreter: about 130 ms a page
  for `examples/room.fpr`, against 0.5 ms compiled (Mac mini M4).
- **Store format.** Sol reads and writes the text form (`Lines`). A store that was
  compacted to a binary form is refused by name.
- **`WriteFile`** leaves a file only its owner can read (0600); compiled, it follows
  the umask.
- **Took** counts whole milliseconds.
- **At the end** Sol closes each page with code 1001; the compiled server drops the
  connection. The page's script reconnects either way.
- **Pins.** Leave `use` unpinned in an app that runs both ways. The compiler's hash
  of a module covers what it imports and Sol's does not, so a pin fits only one.

## How

The parts that decide what an app or a page observes are modules of their own, and
both servers use them:

| Module | Holds |
| --- | --- |
| `std/mvu` | a turn: `update`, and the commands answered inside it |
| `std/livewire` | the page, every frame in both directions, the journal's records |
| `std/livefields` | what of a model is written, when, and how it comes back |
| `std/kvlines` | the store's text lines (`std/kvlog`'s) |

What is left differs because it must. `std/live.fpr` is actors over sockets.
`sol/lib/live.sol` is one state and one turn at a time, on `View.liveApp`
(`sol-vm/Sol/WebLive.hs`), which owns the sockets, threads and timers.

`use "std/live"` finds the right one: a program Sol runs gets `sol/lib/live.sol`
(`standIns` in `sol-vm/Sol/Mod.hs`). That is a list of two, not a rule about folders: the
other is `std/apihttp`, which sends an API client's requests.

## What changed in Sol for it

- **A portable program's `main` may do immediate work.** `fpr sol app.fpr` ran `main`
  as a transaction and refused one that reached an operation such as `appendNow`. It
  now runs such a `main` as an immediate statement. Every program that ran before
  runs as it did. A `.sol` script still says `>` or `>!` itself.
- **`std/program` works in Sol:** `Sys.args`, `Sys.name`, `Sys.exit`, `Sys.stderr` and
  `Sys.readLine` exist there now.
- **A module keeps its names to itself.** `std/wire` has a function `str`. Sol gave it
  to `std/json`, which `std/wire` imports and which means the built-in one, so
  `use "std/wire"` failed unless `std/json` had been imported first.
- **So does a script.** One that defines `str` or `filter` no longer changes what its
  imports, or `"{…}"`, mean by those names.

`View.live`, `Live.serve` and `Live.serveApp` are gone. A script that used them passes
its app to `Live.driver`; `sol/examples/live-counter.sol` shows how.

## Tests

- `sol-live`: `examples/room.fpr` from Sol, compiled, and from Sol again over one store;
  `tests/mvu/liveparts.fpr`, which uses every other part, on both servers against one
  expected transcript. Without Node's `WebSocket` only the pages are compared.
- `mvu-drivers`: the shared timer test, compiled and in Sol.
- `std-shared`: `livefields`, `names` and `program`, one source on both sides.
- `std-sol`: `solownnames`.
