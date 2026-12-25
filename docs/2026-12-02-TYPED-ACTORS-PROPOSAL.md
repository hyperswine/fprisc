# Typed actors: `Actor q`, `Self q` and typed replies

Kind: proposal, the **1.0 design**. Written against `bb9b3ae` (2 Dec 2026).

**Status (13 December 2026):** phase T0 (§6) is in as [`std/typedactor`](2026-12-13-TYPED-ACTORS-T0.md); T1, [one request shape](2026-12-13-TYPED-ACTORS-T1.md), is in too, and so are T2, [the typed builtins behind a flag](2026-12-13-TYPED-ACTORS-T2.md), and T3, [the typed builtins as the default](2026-12-13-TYPED-ACTORS-T3.md). T4, [only typed handles](2026-12-13-TYPED-ACTORS-T4.md), is in as well: the `Int` handles are gone, `Reply` is linear, and `check` takes the message type as a value (`@Query.mailbox`), which §4.3 did not say. The T0 page also records a hole in §4.1: an answer nobody waits for is read as a message.

**Status (9 December 2026):** typed actors are in 1.0 (Jack, 9 December), which reverses the 8 December note below. Where this page and the 19 November Q4 decision differ, Q4 stands.

**Status (8 December 2026):** Q4 was amended by the
[v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.4. 1.0-rel **freezes
the current actor API** (`Int` handles, as implemented). Typed actors ship in
**1.x as an additive typed wrapper** over that API, not as a 1.0 breaking
change that replaces `spawn` / `send` / `receive`. `Int` handles remain part
of the 1.0 surface, not merely an unsafe escape. This page remains the 1.x
design. Where it would replace the frozen `Int` API rather than wrap it, the
8 December amendment wins and this page should be read as a wrapper design.

Fills the gap the core spec originally named: Q4 decided "a typed `Actor msg`
handle with typed `receive`, and `Int` handles only as an unsafe escape"
([core spec](2026-11-19-V1-CORE-SPEC.md) §Q4). That one-line decision is
superseded for 1.0 as above. This page is still the design for the 1.x wrapper.

## 0. The proposal in one paragraph

Handles keep their runtime form, one machine word, so codegen, the per-sender
rings, ARC and the QOS wire are untouched. Only the types change.
`spawn : (Self q -> a) -> Actor q`; `receive : Self q -> q`; `send : Actor q -> q -> Result Unit String`.
`Self q` is the mailbox you own and may receive from. `Actor q` is an address
anyone may send to. A request that expects an answer carries a
`Reply r` slot in its constructor, so each request kind fixes its own reply type:
`call : Me -> Actor q -> (Reply r -> q) -> Result r String`. One request envelope
replaces the two in use today. Handles that cross a unit boundary (QOS lookup,
plugins, an `Int` from old code) are checked once at the boundary against a type
fingerprint the runtime stores at spawn.

## 1. The problem, from the code

The builtin table types every handle as `Int` and every message as a free type
variable (`compiler/Infer/Builtins.hs`):

```
send    : Int -> a -> Result Unit String          -- line 107
receive : Int -> a                                -- line 110
spawn   : (Int -> a) -> Int                       -- line 121
myself  : Int -> Int                              -- line 125
```

`receive : Int -> a` is an unchecked cast: the caller picks the type. The
semantics page says so: "A received message has no declared type; it is
whatever the receiver's code uses it as" ([v1.0 semantics](2026-11-26-V1-SEMANTICS.md)
§10, line 396). `SEMANTICS.md` line 62 calls `receive` "typed unsafely" and
relies on a trailing `_` arm to queue messages the type does not name. What
that costs in the tree today:

| where | what goes wrong | what the compiler says now |
|---|---|---|
| `examples/swarm.fpr`:231, 234 | `keeper` replies `Unit` to `Stop` and an `Answer` record to `Step` on the same channel; `quit` (:256) reads the `Stop` reply as `Result r String` with `r` free | nothing |
| `std/mvu.fpr`:668–675 | `textRender` answers `Dims` with a pair, `Poll` with a triple and `Render` with a pair of different meaning, all through one `replyTo` | nothing |
| `std/mvu.fpr`:185–192 | `portStep` takes `PortQ` constructors *and* bare `(tag, arg)` string tuples from the same mailbox; the `_ -> m :: q` arm treats anything that is not a `PortQ` as an event | nothing |
| `examples/service.fpr`:68–72, 116 | `ask` returns the whole `Reply` sum, so every call site needs a `_ -> 500` / `_ -> 0` arm for replies that cannot happen | nothing; the arm is dead code that looks live |
| any unit | `receive a` on a handle that is not the current actor's | nothing; at run time it "ends the program" (semantics §10, line 395) |
| `core/prelude.fpr`:787–798 vs `std/actor.fpr`:107–151 | two request envelopes: `serve`/`ask` send `(replyTo, q)` and answer bare `r`; `call`/`reply` send `(me, id, q)` and answer `(id, r)`. A server written for one hangs or misreads a client written for the other | nothing |

Every signature on these paths is `unsafe` (`call : unsafe Int -> Int -> q -> Result r String`).
For actors, that is all the safety line can say today.

## 2. Goals and non-goals

Goals

- A message of the wrong type, a reply of the wrong type, or a receive on
  someone else's mailbox is a compile error, not a runtime surprise.
- No runtime cost. A handle stays one word; no tag check on receive; no new
  allocation on send. Builtin static mailboxes and the WCET bound are unchanged.
- The wire does not change, so separately compiled units (QOS plugins) still agree.
  The reason `std/actor` uses tuples today (`std/actor.fpr`:105–106) keeps holding.
- One request/reply envelope for the whole tree.
- The same signatures in the native profiles and in Sol.

Non-goals (here)

- Session types (protocol order: "open before read"). Section 8 says where
  they would sit; nothing below needs them.
- Typed supervision trees. `std/supervisor` keeps working over the new handles.
- Distribution across machines. QOS URL addressing gets a checked boundary
  (4.3), not a new transport.

## 3. Types

### 3.1 Three handle types

| type | what it is | made by | allows |
|---|---|---|---|
| `Self q` | the mailbox the running actor owns | `spawn`'s argument; `Actor.withMailbox` for the main actor | `receive*`, `yield`, getting `Actor q` and `Me` from it |
| `Actor q` | an address that accepts `q` | `spawn`, `Actor.of : Self q -> Actor q` | `send*`, `kill`, `call`, `receiveFrom` (as the sender to wait on) |
| `Me` | "the running actor", with no mailbox type | `myself : Unit -> Me`, `Actor.me : Self q -> Me` | waiting for a reply to a request it made (`call`), identity |

All three are the same word at run time. `Me` is the new piece. It exists so
library code (`call`, `ask`, `std/live`'s `ask`) can wait for an answer without
being able to `receive` at an arbitrary type. `myself` keeps its name and drops
its dummy argument: today it is `myself 0` (`Int -> Int`), afterwards `myself Unit`.

Why not `myself : Unit -> Self q`? With `q` free, it generalises, and any code
could call `receive (myself Unit)` at any type. That is the hole this page
closes. Only `spawn` (and `withMailbox` for `main`) produce a `Self`, and they
fix `q` from the body that uses it.

### 3.2 The builtin table, before and after

```
spawn          : (Self q -> a) -> Actor q
spawnCap       : Int -> Int -> (Self q -> a) -> Actor q
spawnOn        : Int -> (Self q -> a) -> Actor q
spawnCapOn     : Int -> Int -> Int -> (Self q -> a) -> Actor q
spawnHeap      : Int -> (Self q -> a) -> Result (Actor q) String
send           : Actor q -> q -> Result Unit String
sendLinear     : Actor q -> q -> Result Unit String      -- linearity shape unchanged
sendArc        : Actor q -> q -> Result Unit String      -- sendFrozen after the ARC amendment
receive        : Self q -> q
receiveRes     : Self q -> Result q String
receiveNow     : Self q -> Result q String
receiveUntil   : Self q -> Int -> Option q
receiveFrom    : Self q -> Actor p -> q
receiveFromRes : Self q -> Actor p -> Result q String
receiveFromNow : Self q -> Actor p -> Result q String
receiveFromUntil : Self q -> Actor p -> Int -> Result q String
myself         : Unit -> Me
yield          : Self q -> a                              -- as today, on your own handle
kill           : Actor q -> Unit
```

`receiveFrom me a` filters by sender. The message is still one of *my* `q`s:
the sender's own message type `p` does not matter, because it is sending into my
mailbox. The QOS-only actor builtins (`Sys.spawnApp`, `Sys.actInfo`) move with
the rest of the QOS-live set to the `--foreign` host file (core spec §5); they
take `Actor.Any` (4.2).

### 3.3 One message type per mailbox

`spawn f` infers `q` from what `f`'s body does with `receive`. Each actor has
exactly one message type. Most actors in the tree already work this way by
convention; now the compiler checks it. An actor that hears several kinds of thing declares
a sum:

```
PortQ = Type (PDrain (Reply (List (String, String)))
            | PBarrier (Reply Unit)
            | PEvent String String).
```

That is `std/mvu.fpr`'s port with its catch-all turned into a named
constructor. The senders that today send a bare `("set", "cap 9")` send
`PEvent "set" "cap 9"`. Section 6 counts how often this rewrite is needed.

The trailing-`_` rule in `SEMANTICS.md` line 62 ("a trailing `_` is never an
error ... the catch-all is how a loop queues the messages the type does not
name") then has nothing to excuse. Proposed: on a `receive` result, a `_` arm
after all constructors are covered is the same warning as anywhere else.

## 4. Requests and replies

### 4.1 `Reply r`

```
Reply r                                      -- abstract; at run time (caller, id), two words
call       : Me -> Actor q -> (Reply r -> q) -> Result r String
callSure   : Me -> Actor q -> (Reply r -> q) -> Result r String
callWithin : Int -> Me -> Actor q -> (Reply r -> q) -> Result r String
reply      : Reply r -> r -> Result Unit String
```

The caller passes a constructor applied to everything but its last field. That
partial application already has exactly the type `call` wants, so no new syntax
is needed:

```
Query = Type (Get String (Reply (Option String))
            | Put String String (Reply Unit)
            | Keys (Reply (List String))
            | Count (Reply Int)).

store st q = case q of
    Get k r   -> _ = reply r (Map.get k st); st
  | Put k v r -> _ = reply r Unit; Map.insert k v st
  | Keys r    -> _ = reply r (Map.keys st); st
  | Count r   -> _ = reply r (Map.size st); st.

route me store req = case call me store (Get (String.dropLeft 4 req.path)) of
    Ok (Option.Some v) -> Http.text 200 v
  | Ok Option.None     -> Http.text 404 "no such key\n"
  | Err why            -> Http.text 503 "{why}\n".
```

`swarm`'s keeper becomes `Step ... (Reply Answer) | Stop (Reply Unit)`. Replying
`Unit` where an `Answer` is due no longer typechecks. `service`'s dead `_ -> 500`
arms go, and the `Err` arm that remains is a real failure (`dead actor`, `mailbox full`).

**Run time.** `call` builds `Reply` from `(me, Sys.nextId Unit)` and sends the
constructed message. `reply (caller, id) v` sends `(id, v)` to `caller`.
`awaitReply` keeps today's logic (`std/actor.fpr`:124–141): only messages from
the callee, stale ids dropped, `dead actor` when the callee ends. So the wire
is unchanged: a `Reply` is the `(from, id)` pair `std/actor` already uses.

**The one cast.** The reply lands in the caller's mailbox, which may have a
different `q` or none (`Me`). `awaitReply` reads it with an internal
`receiveFromRes` at type `(Int, r)`. That is a cast, and it is sound because
`Reply r` can only be made by `call`, and `call` fixes `r` from the
constructor. This one audited site in `std/actor` replaces an unchecked cast
at every `receive`. Mark it `unsafe` and comment it as the only one.

> **Corrected 25 December 2026.** The argument misses a case: the callee can
> `tell` its caller something else before it answers, when the request carries
> the caller's address. The cast then read that message as `(id, r)`. An answer
> is now marked as one in the mailbox, and only the wait for it takes it
> ([typed actors, T4](2026-12-13-TYPED-ACTORS-T4.md), last change).

**`Reply` is affine, not linear.** A server that never replies leaves the
caller to its deadline or to `dead actor`, as today. Making `Reply` linear
(must answer exactly once) is attractive, but it fights `serve`'s
copy-out-of-turn model and supervisors that drop a request on restart.
Section 8 lists it as open.

### 4.2 `serve` and `ask` on the new envelope

```
serve : Self q -> (st -> q -> st) -> st -> a
ask   : Me -> Actor q -> (Reply r -> q) -> r          -- askSure semantics, traps on Err
```

The handler replies with `reply` from inside its arms, as in 4.1, instead of
returning `(st, r)`. The old shape, one `r` for every request, is the source of
the `Reply`-sum-plus-dead-arms pattern. `Sys.loop`'s turn rule is unchanged:
the request dies with the turn, and a `Reply` is two immediates, so keeping
it in state across turns (deferred answers) costs nothing.

The `(replyTo, q)` envelope of `core/prelude.fpr`:787–798 and `std/actor`'s
`sendAwait` / `awaitFrom` (no correlation id, :151–160) are retired. Their
callers move to `call`. The wire then has one request shape.

`Actor.Any` is an `Actor q` with `q` hidden. Code that only forwards, kills or
compares handles uses it (supervisors, registries, `Sys.actInfo`). You cannot
send to an `Actor.Any` without the checked conversion of 4.3.

### 4.3 Handles that cross a boundary

Three ways to get a handle the compiler did not see spawned:

1. **QOS lookup by name or URL**, and handles passed in by a separately compiled `.qa`.
2. **An `Int` from code not yet migrated.**
3. **A handle read back from a durable store or a message decoded from the wire.**

For each:

```
Actor.unsafeFromInt : Int -> Actor q              -- unsafe; the escape Q4 keeps
Actor.toInt         : Actor q -> Int              -- safe: identity, logging, tables
Actor.check         : Actor.Any -> Result (Actor q) String
Actor.lookup        : String -> Result (Actor q) String   -- QOS; the same check
```

`Actor.check` needs a run-time witness of `q`. The proposal: `spawn` stores one
word in the actor's control block, the fingerprint of `q`. That is the same
structural hash the compiler already computes for `@Msg` wire codecs, read off
the inferred `q` at the `spawn` site. `check` compares fingerprints and
answers `Err "actor accepts <T>, not <U>"`. Cost: one word per actor and one
compare per crossing. Nothing on the send/receive path.

This adds a field to the ACB, whose minimalism is a stated design goal. The
alternative is a side table keyed by actor id, filled only when a handle is
exported (QOS `register`). It costs nothing for actors never looked up, but it
answers `Err "unknown"` for handles that were never registered. Section 8 lists
the choice as open.

**Live reload.** When `fpr commit` replaces a module that owns a named actor,
the new message type must accept everything the old one did. That is the same
superset rule the signature diff already applies to exports. Constructors may
be added and none removed or changed. A replacement that breaks this is refused at
commit time, before any running sender can reach it.

## 5. Where this touches other decisions

- **Builtin / bare metal (Q4, ARC amendment A5).** The types are phantoms, so the
  minimal cooperative scheduler pays nothing. `Reply r` is two immediates and fits
  A5's flat-message rule, so `call` works in Builtin units where `sendFrozen` does not.
- **Linearity.** `sendLinear`'s shape (`[LU, LL] -> LU`, `Builtins.hs`:523) is unchanged; `q` may be linear.
  `Self q` must not leave its actor: a `Self` captured into a message or a
  closure that is sent is a compile error, the same kind of refusal `Sys.loop`
  gives for a `Vector` in state. That turns semantics §10's "receiving on a
  handle that is not the current actor's ends the program" into a type error.
- **MVU and Live.** `std/mvu` and `std/live` own their actors' mailboxes. App
  code sees `Ev msg`, `Cmd msg` and `Sub msg`, which are typed already. The change is inside
  the library: the loop's mailbox type becomes a sum of `Ev msg` and its
  internal protocol, instead of a catch-all.
- **Sol.** Sol's VM checks nothing at run time and has unbounded mailboxes
  (semantics §10, Q6). The same signatures typecheck in `Sol/Infer.hs`'s
  builtin table, and the VM ignores the phantoms. `@Msg` fingerprints already
  exist on both sides, so `Actor.check` behaves the same.
- **Effects (Q3).** Independent. If an effect bit lands, `send`/`receive` carry
  it like any other effect. Nothing here assumes it.

## 6. Migration

Call sites today: actor primitives and their wrappers (`spawn*`, `send*`,
`receive*`, `myself`, `call*`, `ask*`, `serve`, `reply`), counted by name with
`grep -E` over `.fpr`/`.sol`: core 72, std 531, examples 214, tests 851, sol 28.
18 std modules call `receive` or `spawn` directly. The `qos` repository has its own
count. It is the larger consumer of `Int` handles across units, so 4.3 matters
most there.

| phase | what | done when |
|---|---|---|
| T0 | `Actor q`, `Self q`, `Me`, `Reply r`, `Actor.Any` exist as aliases of `Int` with the safe API above; old `Int` builtins unchanged | the new API compiles beside the old; no behaviour change |
| T1 | `std/actor` and the prelude move to the one envelope (`call`/`reply`, `serve` replying in-arm); `sendAwait`/`awaitFrom` and the `(replyTo, q)` shape deprecated | conformance green on native and Sol; wire captures identical for `call` |
| T2 | the typed builtin table behind `FPR_TYPED_ACTORS=1`; std modules migrate one by one, using `Actor.unsafeFromInt` where a boundary is not yet designed | std compiles under the flag with every `unsafeFromInt` listed in a census |
| T3 | examples and tests migrate; negative tests added (below); the flag becomes the default, and `FPR_UNTYPED_ACTORS=1` stays one release as an escape | `check-all` green with the default on |
| T4 | the `Int`-typed builtins are removed from Base; `Actor.unsafeFromInt` stays, `unsafe` only. ACB fingerprint or side table (4.3) lands with `Actor.check` and QOS `lookup` | Q4's row in the core spec's status table reads done |

A tool in the style of `tools/unsafe-fixup.py` can do most of T2/T3
mechanically. It rewrites `(from, id, q) = m; ... AC.reply (from, id) v` into a
`Reply` field and `myself 0` into `myself Unit`, and it prints every `receive`
whose result is matched with a catch-all so a person can name the missing constructor.

**Negative tests** (`tests/typed-actors/`, compile errors with the message checked):
reply of the wrong type (the `swarm` shape); `receive` on an `Actor`; sending a
`q` to an `Actor p`; a `Self` captured into a sent message; two different message
types received in one actor body; `Actor.check` refusing a mismatched
fingerprint at run time. **Positive tests:** the four rows of section 1 rewritten,
the same output byte for byte, native and Sol.

## 7. Alternatives considered

- **A tag check at `receive`.** Every message carries its type's fingerprint;
  `receive` traps on mismatch. Sound, but it costs a word per message and a compare
  per receive, finds the bug at run time, and does nothing for reply types.
  The fingerprint survives here only at boundaries (4.3).
- **Typed channels instead of mailboxes** (Go, CML). One actor would own many
  channels, each with its own type, so the several-sources problem of 3.3
  disappears. Rejected for now: the runtime's model is one mailbox per actor with
  per-sender rings (`actors.c`), QOS addresses actors rather than channels, and
  the WCET model counts mailboxes. A typed `Port p` on top of mailboxes could give
  most of the benefit later, if 3.3 turns out to need it.
- **Row-polymorphic variants** (`Actor [Get | Put | ..r]`). They would let a
  library accept "any mailbox that includes these constructors". Worth it only
  if the 3.3 rewrite turns out common. Section 6's census decides.
- **Adapters** (Akka Typed's `messageAdapter`: `Actor.map : (p -> q) -> Actor q -> Actor p`).
  The adapter must run somewhere: in the sender (the handle becomes
  `(Int, closure)`, no longer one word, and the wire changes) or in a
  forwarding actor (a hop and a mailbox per adapter). Deferred until a real
  case needs it.
- **Leave `receive` untyped, type only `call`/`reply`.** It fixes the reply
  rows of section 1 but not the port, the foreign-handle receive or Q4's
  decision. Not enough.

## 8. Open points

1. ACB word vs side table for the fingerprint (4.3).
2. Should `Reply` be linear (answer exactly once)? It would catch the server
   that forgets to answer, but it needs a story for supervisors that drop
   requests on restart, and for `serve`'s copy-out of turn state.
3. The main actor: `Actor.withMailbox : (Self q -> a) -> a` around `main`'s
   body, or a typed `main : Self q -> Int` form? The first keeps `main`
   unchanged for programs that never receive. Most don't.
4. Fingerprint stability: `@Msg` hashes structure. Is renaming a constructor a
   new type (yes, with a structural hash) and is that what live reload wants?
5. Session types later: a `Session s` index on `Actor` (`Actor (Open ⊸ Reading)`)
   would sit on top of this without changing `Self`/`Actor`/`Reply`.
   That is where driver protocols (`std/osfs`, QOS device services) would go.
6. Where `Me` lives in Sol, whose top-level `>` statements run on an implicit
   main actor.
