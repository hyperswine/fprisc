# The std error policy (25 December 2026)

Kind: delivery record for phase 3 of the
[cleanup intent](2026-12-17-INTERNALS-AND-API-CLEANUP-INTENT.md) (§2.4), built
on its two recommendations, D1 and D2. Neither was a recorded decision of the
owner's; the points that still want one are in the last section.

## The policy

1. **A failure of the outside world is a `Result`.** A file that will not
   open, an actor that has ended, a full mailbox, a store that cannot append:
   the function answers `Err` with the reason in words.
2. **No twin stops instead.** There is one function for one job. A caller that
   cannot go on says so in its own code:

   ```
   Result = use "std/result".
   n = Result.unwrap (T.callSure me counter Count);
   _ = Result.unwrap (Result.context "saving the cart" (KvLog.tryPut key cart db));
   ```

   `unwrap` answers the value, or stops the actor with the reason. `context`
   puts what was being done in front of the reason: `saving the cart: disk
   full`. Both are new in [std/result.fpr](../std/result.fpr), and they are the
   only way std turns an `Err` into a stop.
3. **`error` is for a mistake in the program.** A broken contract (a negative
   count, two message ports for one frame) or a state the module's own code
   rules out. The message names the function and the rule.
4. **Absence is an `Option`.** A lookup that can only miss answers `Option`. One
   that can miss or find the wrong kind of thing answers `Result`, so the two
   can be told apart.

## What was removed

Each old name is a compile error that says what to write, natively and in Sol,
in the program's own name for the module:

```
unbound name: T.callOrDie (removed from std on 25 December 2026; to stop on a
failure write Result.unwrap (T.callSure me actor request), with Result = use "std/result")
```

| Removed | Module | Write |
|---|---|---|
| `sendOrDie who m` | `std/actor` | `Result.unwrap (send who m)` |
| `tellOrDie a m` | `std/typedactor` | `Result.unwrap (T.tell a m)` |
| `callOrDie me a q` | `std/typedactor` | `Result.unwrap (T.callSure me a q)` |
| `put key value db` | `std/kvlog` | `KvLog.tryPut key value db`, handled or unwrapped |
| `sync db` | `std/kvlog` | `KvLog.trySync db`, which also says whether a posted write failed |
| `await fd p` | `std/poller` | `Poller.awaitResult fd p` |
| `svcCall me a q` | `std/gameframe` | `Result.unwrap (MV.svcCallRes me a q)` |
| `portSync me p` | `std/gameframe` | `Result.unwrap (MV.portSyncRes me p)` (it was private as `_portSyncRes`) |
| `serviceValue label r` | `std/gameframe` | `Result.unwrap (Result.context label r)` |

`KvLog.sync` was not a panic twin: it waited and told nothing, so a failed
posted write was lost. `std/live` called it when a session ended; it now calls
`trySync` and reports a failure on stderr.

The compiler knows a removed member by the members its module still has
(`callOrDie` asked of a module that defines `callSure` and `callVia`), so the
advice needs no file path and reads the same on both hosts
(`removedTwin` in [compiler/Infer.hs](../compiler/Infer.hs)).

## What still stops, and why

[std/panics.tsv](../std/panics.tsv) lists every definition in std that stops
its caller: 96 stops in 66 definitions of 23 modules.

| Kind | Stops | Meaning |
|---|---|---|
| `argument` | 64 | the caller broke the function's contract |
| `invariant` | 13 | a state the module's own code rules out |
| `insist` | 1 | `Result.unwrap` itself |
| `runner` | 8 | see below |
| `escalation` | 2 | an actor std started ends itself with the reason: a supervisor that gives up, the reload watcher that cannot reach its runner |
| `world` | 8 | owed: see below |

**Runners stay.** `run`, `runLive`, `runWith`, `run2`, `run3`, `game` and
`gameLive` of `std/gameframe`, the driver of `std/game` and the server of
`std/live` are what a program hands itself to. They answer when the program is
over, so one that cannot start ends the program with the reason. Each has a
form that answers a `Result` (`runResult` and the others) for a program that
wants to go on. They are kept because of a rule of the language: a `main` that
answers `Err` exits 0 and prints nothing
([semantics §2](2026-11-26-V1-SEMANTICS.md)). With `run` answering a `Result`,
`main = MV.run me cfg app.` would turn "the display is gone" into a silent
success.

**Eight stops are owed.** They are failures of the world in functions that
have no `Result` form yet: a read of `std/kvlog` when its actor does not answer
(`get`, `keys`, `size`, `history`, `at`), four places in `std/store`, and the
register of `std/live` not answering a session. Each is to become a `Result`
or be given another kind. Changing them changes the type of functions that
applications call often, which is a larger step than removing a twin.

[tests/sol-checks/std-panics.sol](../tests/sol-checks/std-panics.sol), in the
push tier, holds the file to std. It fails on:

- a stop in std with no row, or a row whose count no longer matches;
- a row with no stop behind it;
- a kind that is not one of the six, or `insist` on anything but
  `Result.unwrap`;
- more than eight `world` stops. That number may only go down.

So a new stop in std is a line in that file, with its kind and reason, where a
reviewer sees it. It counts calls of the prelude's `error` and of
`Result.unwrap` in source text, outside comments and strings.

## Accessors

The survey found the rule already kept, so nothing changed type:

- **`Option` for absence:** `List.get`, `List.find`, `Map.get`, `SortedMap.get`,
  `FixedMap.get`, `Json.field` and its typed forms, `String.indexOf`,
  `Http.header`, `KvLog.get`, `Store.get`.
- **`Result` where a miss and a wrong kind differ:** `std/jsondoc`, `std/lens`,
  `std/cli`, `Supervisor.lookup`.
- **Four accessors answer a default,** and say so where they are defined:
  `Job.field` and `LiveWire.param` and `LiveWire.textField` answer `""`,
  `Json.stringListField` answers the empty list and leaves out members that
  are not strings. They are conveniences over an `Option` form that stays
  beside them.

## Uses in this repository and others

Here: one use in std (`std/watch`), 22 test and example files rewritten, with
no line moved. The conformance cases pass on both hosts.

Elsewhere, counted on 25 December, read only. Each repository is pinned to its
compiler, so nothing breaks until it moves its pin, and the compile error then
names each rewrite:

| Name | Uses |
|---|---|
| `sendOrDie` | qos 12 (5 files: `std/qpublication.fpr`, `std/devreload.fpr`, `std/loader.fpr`, `tests/mailboxproc.fpr`, one evidence file) |
| `tellOrDie` | qos 1 (`tests/sdk-system/actors.fpr`) |
| `svcCall` | qos 3 (`tests/guishell.fpr`, `tests/gfxmemory.fpr`) |
| `portSync` | qos 2 (`tests/qpublication.fpr`, `tests/livereload.fpr`) |
| `KvLog.put` | logbook 1 (`src/logbook.fpr`) |
| `callOrDie`, `serviceValue`, `KvLog.sync`, `Poller.await` | none |

QOS's own `Hosted.after` and `tryAfter`, which the intent names, are a twin in
QOS's library and are not touched here.

## Left for the owner

- **Plain names for the survivors.** `tryPut`, `trySync`, `awaitResult`,
  `svcCallRes` and `portSyncRes` keep their names, so no name changed its
  meaning in this step: `_ = KvLog.put key value db` used to stop on a failure,
  and under a `put` that answers a `Result` it would ignore one without a
  word. Once the other repositories have moved past this change the short
  names are free. `std/readiness` and `std/crypto` already have an `await` that
  answers a `Result`, so `Poller.awaitResult` is the odd one.
- **A thrown-away `Result`.** Nothing refuses `_ = KvLog.tryPut key value db`.
  The policy puts the choice in the caller's code; it does not make the caller
  choose.
- **A `main` that answers `Err`.** If it ended the program with the reason and
  a nonzero exit, the runners could answer a `Result` and the `runner` kind
  would go.
- **The eight owed stops.**
