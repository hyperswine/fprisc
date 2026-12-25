# Only typed actor handles: typed actors, phase T4

Kind: record of work, and how to move a program. Design:
[typed actors proposal](2026-12-02-TYPED-ACTORS-PROPOSAL.md). Before it:
[T3](2026-12-13-TYPED-ACTORS-T3.md), whose table says how to move a program that
calls a handle `Int`.

Three changes, for `fpr` and for Sol. **The first two break programs.** The owner
chose each of them on 13 December 2026: no release with both kinds of handle, one
answer checked at compile time, and the message type recorded beside the actor.

1. **The `Int` handles are gone**, and `FPR_UNTYPED_ACTORS` with them. The
   compiler has one table of actor builtins (`compiler/Infer/Handles.hs`).
2. **A request is answered exactly once.** `Reply r` is linear.
3. **A handle whose type was lost can be checked**, with `register` and `check`.

QOS, its shell and the app repositories have not been moved. They must be, before
they take the version that has this.

## A request is answered exactly once

`T.reply to v`, `T.replySure`, `T.passOn self to b request` (another actor answers)
and `T.answerAside self to work` (a new one does) each use it. Twice, or on some path not at all, is an error that says so:

> linear variable 'to' used 0 time(s), expected exactly 1. A request is answered
> exactly once: reply to it, pass it on, or give it up with std/typedactor's
> `unanswered`

A message that holds a `Reply` is linear too, so dropping a request whole
(`| _ -> st`) is refused. `T.unanswered request` gives it up on purpose; the caller
waits until its deadline or the actor's end. `T.later to` keeps one past its turn, in
a state or a collection; from there on answering it once is the program's to get
right, and `T.now` gives it back.

An answer names who may give it: at run time a `Reply` is (caller, request id,
holder), and `passOn` sends the request on, then tells the caller the new holder. So a call that was
passed on ends when the **new** holder dies. That was T0's "not caught" list.

## A handle whose type was lost

`AnyActor` is an address whose message type is not known: what `std/supervisor`
keeps, or what QOS finds under a name.

```
Query = Type (Get Int (Reply Int) | Stop).
who = T.register @Query.mailbox a.          # records it; answers an AnyActor
case T.check @Query.mailbox who of
    Ok a -> T.call me a (Get 1)
  | Err why -> ...
```

`check` answers `Err "unknown"` for an actor nobody registered,
`Err "actor accepts Print, not Query"`, or `Err "actor accepts another Query: its
constructors differ"`. To register one actor with two types is a panic.

`@Query.mailbox` is the message type as a value, a `Mailbox Query`. The proposal's
`check` took the handle alone; it needs something to compare with, so the type is
named. The compiler writes a hash of the declaration: the type's name, constructors
and fields, and those of every type it names. Two programs that declare the same
`Query` agree, wherever the declaration stands. A type with parameters is refused;
declare the message type without them. A `use`d module's type is
`@Store.Query.mailbox` (and its codec `@Store.Msg`, which native programs could
not name before).

The record is a table beside the actors, filled only by `register`. An actor that
is not registered costs nothing. An entry stays after its actor ends (an
actor's block is never used again), so register services, not one actor per
request.

## The std services

| module | now |
|---|---|
| `std/actor` | takes `Me` and `Actor q`; a request carries the caller's address, `Actor (Int, r)`, from `answersTo me`. `session` and `sessionCallUntil` are gone |
| `std/typedactor` | `callUntil deadline me a req`; `openSession`, `callVia`, `closeSession` for many calls through one helper; `register`, `check`, `untyped` |
| `std/clock` | `receiveWithin ms self` |
| `std/supervisor` | `child name body`, `named @Q.mailbox name body`, `namedWith cap ...`; `lookup me sup @Q.mailbox name` answers a `Result (Actor Q) String` |
| `std/readiness`, `std/poller` | no `Int` in their types |
| `std/mvu` | a renderer is an `Actor (Rv st vs)` and answers with `T.reply`; `input` is an `Option`; `SPort` and `SEvents` name actors made with `spawn MV.port` and `spawn MV.eventsPort`; `svcCall` takes a request that ends in a `Reply`. The input calls without a deadline, which nothing here used, are gone |

QOS uses `session` in five files; `openSession` and `callVia` replace it.

## Closure isolation, 15 December 2026

Native and Sol inference check captured bindings after type solving. A worker
must use its own mailbox. Compute an address before creating the worker.

```fpr
target = T.address parent;
child = spawn (fn mine -> T.tell target (receive mine));
```

A local callback may still receive on its owner. The check follows lexical
aliases and recognises spawn signatures, including curried placement and
capacity variants. It checks function-valued messages passed to send too.
A closure that only calls `T.address parent` inside the child still captures
the mailbox. The ticker in `std/termapp` illustrates the migration.

## Answers are messages of their own kind, 25 December 2026

A program with no `unsafe` in it, accepted by the compiler, could end in a
segmentation fault:

```fpr
serving st q = case q of Greet who r -> _ = T.tell who 5; _ = T.reply r 42; st.
# the caller:  T.call me service (Greet (T.address self))
```

An answer was an ordinary message `(id, r)`, and the call read the next message
from the service as one: here the number 5. The same happened in the prelude's
`ask`, in `T.aside` (a helper that tells its starter something) and in `T.tidy`
(an actor that told itself something). The other way round, an answer that came
after `T.callUntil` had given up was read by the next `take` as a message.

Now an answer carries a mark in the mailbox, on its pair `(id, answer)`:

| Built-in | What it does |
|---|---|
| `Handle.answer to id r` | queues the answer to request `id` |
| `Handle.moved to id next` | says that `next` has the request now |
| `Handle.await me holder id deadline` | waits for the answer from the actor that has the request, and follows it when it moves |
| `Handle.dropLate id` | drops the answers to requests before `id` |

- The ordinary receives never give a marked message to a program. One that they
  meet is late, and is dropped.
- Every call drops the late answers first, so they cannot fill the mailbox of a
  caller that takes no messages.
- `Handle.await` is somebody's word (that the answer is an `r`), like
  `Handle.toActor`: a program that uses it says `unsafe`. The library's functions
  and `ask` do not ask that of their callers.
- Nothing changes in how a program is written. A request takes about a third less
  time than before (a call with an `Int` answer 455 to 300 ns, one that is passed
  on 1,280 to 880 ns, on an M4), because the wait is one call into the runtime.
- Code that builds or reads answers by hand has to use the library's functions
  (`T.reply`, `T.awaitAnswer`). `std/actor`'s own `call` and `reply` keep the plain
  pair `(id, r)`, which services outside this repository write themselves.
- The runtime's actor plane has two new entries, so its version is 10 (11 with
  numbered handles). A kernel and its images are built together, as before.

Cases `typed-actor-answers`, `typed-actor-late-answers` and
`typed-actor-answer-behind`; the runtime's part is at the end of
`runtime/actors_api.inc`'s receives.

## What is not caught statically

- Higher-order launchers can hide the transfer, for example when a helper
  wraps its function argument inside a worker. Sol now checks mailbox
  ownership on receives, including deadline and selective reads, as the
  native runtime already does. This protects the read even when inference
  cannot see the environment.
- `T.unsafeFromInt`, `T.untyped` and the `Handle.*` casts are somebody's word.
- A pinned std module from before this keeps its source, which says `Int`, and does
  not compile. Repin with the compiler move.

## How it was checked

`tests/sol-checks/typed-handles.sol` (every std module in one program, the refusals
by `fpr` and Sol, message types across modules), `tests/conformance/actor-check.fpr`,
`typed-actor-*` and `reply-*`, and the converted tests of each service. The ESP-IDF
and Pi programs are type-checked only: no hardware run was made.
