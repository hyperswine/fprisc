# Untyped APIs review

Kind: review, no code changed. Written against fprisc `main` at `86704234`
(24 December 2026, 7:51 AM AEDT), which was still `origin/main` when this page
was written. It writes up a survey of places where a program can get a value
without the type checker deciding its type. The companion page in QOS covers
QOS's own primitives and wires.

## 1. Scope and method

The question was whether fprisc has untyped APIs, or other places where types
are not checked. "Untyped" here means one of four things:

- an **unchecked cast**: a function that gives a value any type the caller asks for;
- a **free result type**: a signature whose result is a type variable that no
  argument fixes, so the result takes whatever type the caller expects;
- a **language rule** that leaves a type unchecked;
- an **opt-out** that skips type checking.

Boundaries where data arrives as text or bytes and is decoded into a type at
run time are listed separately in §4, and are not counted as untyped. The
`unsafe` marker is about termination, not types, so it is not counted either.

What was done:

- **Built** `fpr` (reported as `fpr 0.25.0-dev`) from `86704234` on x86-64 Linux.
- **Ran** small probe programs natively with `fpr run`, and Sol scripts with
  `fpr sol`. Each probe is a few lines that use one API at the wrong type.
- **Compiled only** the device and register probes, for bare-metal rv64 and a64
  with `fpr compile --system=bare-metal`.
- **Read** the sources and docs for everything else.

Every probe named below was rerun for this page. Where a rerun differed from
the survey, the rerun is what is written.

Not checked:

- The Sol REPL's typing.
- Whether `std/actor`'s reply readers can be fooled across separately compiled units.
- Anything on bare metal or a board: those probes were compiled, not run.
- Whether the lowercase-field rule is relied on on purpose anywhere.

## 2. Findings

### 2.1 The `Handle.to*` built-ins are unchecked casts

`compiler/Infer/Builtins.hs:133-143`:

| Built-in | Signature |
|---|---|
| `Handle.toActor` | `Int -> Actor q` |
| `Handle.toSelf` | `Int -> Self q` |
| `Handle.toMe` | `Int -> Me` |
| `Handle.toAny` | `Int -> AnyActor` |
| `Handle.toMailbox` | `String -> Mailbox q` |
| `Handle.toReply` | `(Int, Int, Int) -> Reply q` |

- **Reach:** built-ins, so any program can call them. No `unsafe` header is needed.
- **Documented:** yes. The comment above them says "`to*` is the library's word
  that the mailbox holds that type; programs use std/typedactor instead"
  (`compiler/Infer/Builtins.hs:131-132`).
  [Only typed actor handles: phase T4](2026-12-13-TYPED-ACTORS-T4.md) says
  "`T.unsafeFromInt`, `T.untyped` and the `Handle.*` casts are somebody's word."
- **Probes (ran):**
  - A user file with no `unsafe` header calling `Handle.toActor 5` compiled and
    ran, and printed `5` through `T.toInt`.
  - `Handle.toActor 5` used as an `Actor` of a request type, in a file headed
    `unsafe base.`, compiled. It panicked at run time with
    "send: target is not an actor", because 5 is not an actor.
  - In Sol, `String.len (Handle.toActor 5)` was refused, because the result is an
    `Actor`, not a `String`. The cast fixes the result type; it does not check
    where the `Int` came from.

### 2.2 `std/typedactor`: `untyped` and `unsafeFromInt`

`std/typedactor.fpr` is the public typed-actor API.

- `untyped : AnyActor -> Actor p` (line 78). It turns any actor into an actor of
  any message type, and needs no `unsafe`.
- `unsafeFromInt : unsafe Int -> Actor q` (line 89). The comment above it says
  "The bare word, for logging, tables and C. `unsafeFromInt` is your word that the
  actor takes `q`; nothing checks it." The caller must be marked `unsafe`.
- The typed route for a handle whose type was lost is `register` (line 104) and
  `check` (line 107). They record and compare a compiler-written hash of the
  message type at run time.

Probes (ran). The actor's body treats its message as `Unit`:

| Probe | Result |
|---|---|
| `T.tell a "text"` sent directly | refused: "Type mismatch in application of tell. I expected Unit here, but this argument has type String." |
| `T.tell (T.untyped (T.any a)) "text"` | compiled; the send answered `Ok ()`, and the actor printed "got unit" |
| the same through `T.unsafeFromInt (T.toInt a)`, caller headed `unsafe base.` | compiled; `Ok ()`, and the actor printed "got unit" |
| `T.unsafeFromInt 7` in a file with no `unsafe` header | refused: "main is unsafe (calls an unsafe-marked function) but has no explicit `main : unsafe ...` signature" |

So the actor received a `String` and used it as `Unit`. Nothing failed, because
the body ignored the message's contents.

### 2.3 `std/actor` reply readers have a free result type

`std/actor.fpr`, public std API:

| Function | Line | Signature |
|---|---|---|
| `awaitReply` | 121 | `Me -> Actor p -> Int -> Result r String` |
| `sendAwait` | 150 | `Me -> Actor m -> m -> Result r String` |
| `awaitFrom` | 154 | `Me -> Actor p -> Result r String` |
| `awaitReplyUntil` | 216 | `Int -> Me -> Actor p -> Int -> Result r String` |
| `sendAwaitUntil` | 233 | `Int -> Me -> Actor q -> q -> Result r String` |
| `awaitFromUntil` | 239 | `Int -> Me -> Actor p -> Result r String` |

In each, `r` is fixed by neither the actor nor the request. By contrast,
`call` (line 104) takes `Actor (Actor (Int, r), Int, q)`, so the reply type is
tied to the service's type. It still takes whatever that service sends next: one
that tells its caller something else before it answers is misread. `T.call` and `ask`
did the same until 25 December 2026
([typed actors, T4](2026-12-13-TYPED-ACTORS-T4.md)); `std/actor`'s functions still do.

- **Documented:** partly. `sendAwait`, `awaitFrom`, `sendAwaitUntil` and
  `awaitFromUntil` are marked "DEPRECATED (13 December 2026)" (lines 142-143).
  `awaitReply` and `awaitReplyUntil` are not marked; `call` and `callUntil`
  use them internally.
- **Probes (ran):** a service answered with a `String`, and the caller used the
  answer as an `Int`.
  - `awaitReply`, `sendAwait` and `awaitFrom`: compiled, then panicked at run
    time with "Int: expected Int or BigInt".
  - `AC.call` with the same service and caller: refused at compile time,
    "Type mismatch in (+). The types Int and String do not match."
  - `T.call` in `std/typedactor`: refused the same way.
  - `awaitReplyUntil` and `sendAwaitUntil`: compiled, but in these probes the
    call answered a deadline error before any reply was read, so the wrong-type
    read was not observed for them. Their signatures have the same free `r`.

### 2.4 Prelude handle helpers

`core/prelude.fpr`. These are internal helpers, but nothing stops user code
from calling them.

| Helper | Line | Signature |
|---|---|---|
| `handleSend` | 165 | `unsafe Int -> a -> Result Unit String` |
| `handleTake` | 167 | `unsafe Int -> a` |
| `handleFrom` | 169 | `unsafe Int -> Int -> a` |
| `handleYield` | 171 | `unsafe Int -> a` |
| `handleOwn` | 545 | `Me -> Actor r` |
| `handleBox` | 547 | `Me -> Self r` |
| `handleAnswer` | 550 | `Me -> Actor q -> Int -> Result (Int, r) String` |

- **Documented:** the comment at lines 159-161 says the interrupt router and the
  log actor "hold handles as Int and use the actor verbs through these. Nothing
  else in the prelude does."
- `handleTake`, `handleFrom` and `handleYield` have a free result type, and
  `handleOwn` and `handleBox` give a handle any message type. (`handleNext`, which
  did the same, went on 25 December 2026. `handleAnswer`, new then, reads the
  answer to a request at any type.)
- **Probes (ran):**
  - `handleTake 0` in a file headed `unsafe base.` compiled, and panicked at run
    time with "receive: not the current actor's handle".
  - `handleNext 0` (gone since) compiled with no `unsafe` header, and `send` to it
    panicked with "send: target is not an actor".
  - In Sol, `handleTake` is not in scope.

### 2.5 Built-ins with a free result type

`compiler/Infer/Builtins.hs`:

| Built-in | Line | Signature |
|---|---|---|
| `device` | 426 | `String -> a` |
| `reg8` | 427 | `a -> Int -> b` |
| `reg32` | 428 | `a -> Int -> b` |
| `Sys.actInfo` | 490 | `Int -> a` |
| `Sys.memStats` | 491 | `Int -> a` |
| `Sys.stkStats` | 493 | `Int -> a` |
| `Sys.poolReset` | 494 | `Int -> a` |

- The comment at line 425 says "device / register access: device : String -> Device (opaque)".
  The declared result is still a free variable, not a `Device` type.
- `Sys.irqInstall`, `Sys.irqOpen`, `Sys.irqDeliver`, `Sys.irqTarget` and
  `Sys.irqAck` (lines 441-446) take interrupt lines as plain `Int`.
- **Probes (ran, posix):**
  - `Sys.actInfo 0` used as a `String`: compiled, panicked with "strlen: not a string".
  - `Sys.memStats 0` and `Sys.stkStats 0` used as an `Int` and added to 1:
    compiled, panicked with "Int: expected Int or BigInt".
  - `Sys.poolReset 0` used as a `String`: compiled, and the process ended with a
    segmentation fault (exit 139).
  - `device "con0"` and `reg32 (device "con0") 0` used as a `String`, and
    `device "con0"` used as an `Int`: compiled, then failed at link time with
    "undefined reference to `fpr_g_device_call1`", because posix has no such symbol.
- **Probes (compiled only, bare-metal rv64 and a64):** the same `device` and
  `reg32` programs compiled, listing `device` and `reg32` as assumed external symbols.

### 2.6 Raw machine access

`Addr.*`, `Mem.*` and `CPU.*` (`compiler/Infer/Builtins.hs:53-81`) have concrete
types (`Addr`, `Int`, `I32`, `I64`). They are not untyped, but they are raw
pointers and registers, and an address can be made from any `I64` with
`Addr.ofI64`.

- **Probe (ran, posix):** `Mem.read32 (Addr.null Unit)` compiled and failed at
  link time with undefined references to `fpr_g_Addr_x2enull_call1` and
  `fpr_g_Mem_x2eread32_call1`.
- **Probe (compiled only, bare-metal rv64):** the same program compiled.
- [Layouts](2026-09-19-LAYOUTS.md) describes typed layouts on top of addresses,
  and says the C "boundary has no layouts, and `L.at` at the top of the function
  is the cast."

### 2.7 Constructor fields written as bare lowercase names are not checked

A field in a `Type` declaration that is written as a bare lowercase name, as in
`Meta = Type (Meta head ver).`, is treated as a type variable, even though the
type declares no parameter. The field then takes any value and gives back any type.

- **Reach:** a language rule, so any program can write such a declaration.
- **Documented:** not in fprisc's docs, as far as this review found. QOS's
  [typed actor handles](https://github.com/hyperswine/qos/blob/main/docs/2026-12-13-TYPED-ACTOR-HANDLES.md)
  page describes the same rule: "a lower-case field takes any value and gives back any
  type".
- **Probes:**

| Declaration | Natively | In Sol |
|---|---|---|
| `Meta = Type (Meta head ver).` | compiled; panicked with "Int: expected Int or BigInt" | compiled; "SOL PANIC: arith OAdd: bad operands (text,1)" |
| `Meta = Type (Meta String Int).` | refused: "The types Int and String do not match." | refused, same message |
| `P a = Type (P a).` | refused, same message | not tried |
| `Meta = Type (Meta Head Int).` (undeclared uppercase name) | refused: "unknown type Head: no declaration, import or alias names it" | not tried |
| `std/game.fpr`'s `Step = Type (More state \| Done result).` | compiled; panicked with "Int: expected Int or BigInt" | not tried |
| `std/actor.fpr`'s `Cap = Type (Static n \| Dynamic n).` | compiled; panicked with "Int: expected Int or BigInt" | not tried |

Each probe stored a `String` in the field and added it to 1.

- **Use in the libraries:** fprisc's own std uses this style, for example
  `std/game.fpr:69` (`Step`), `std/game.fpr:72` (`Job start step`),
  `std/actor.fpr:33` (`Cap`), `std/gameframe.fpr:124-125` (`App`, `LiveApp`,
  `MApp`) and `std/live.fpr:356` (`Rs`).
- **Count (approximate):** a line scan of `std`, `core` and `sol/lib`
  (120 files) matched 42 constructors with a bare lowercase field. It only
  matches single-line declarations, and it also matches a type variable that the
  type declares, so treat 42 as approximate. Matches by file: `std/game.fpr` 16,
  `sol/lib/plparse.sol` 7, `sol/lib/logic.sol` 5, `std/gameframe.fpr` 5,
  `std/actor.fpr` 2, `std/store.fpr` 2, `std/test.fpr` 2, and one each in
  `std/live.fpr`, `std/reloadcatalog.fpr` and `std/view.fpr`.
- Whether a lowercase field is meant as shorthand for a type parameter, or is an
  oversight, is not stated anywhere this review found.

### 2.8 Sol's `# sol:notypes` and `SOL_NOTYPES=1` skip type checking

- `sol-vm/Sol/Main.hs:832-838`: "gradual boundary: `# sol:notypes` in a file
  header opts the run out of the checker", and `SOL_NOTYPES=1` does the same
  from the environment. The comment at line 850 calls the untyped path
  "debugging only".
- **Reach:** public, for Sol scripts.
- **Documented:** yes.
  [Sol typed core and SSA plan](2026-12-09-SOL-TYPED-CORE-SSA-PLAN.md) §12 lists
  as an open decision: "Retire the `notypes` pragma, or accept the old path for it."
- **Probes (ran):**

| Script | Result |
|---|---|
| `print (1 + "x")` | refused: "Type mismatch in (+). The types String and Int do not match." |
| the same with `# sol:notypes` | "[sol] types: skipped (# sol:notypes pragma)", then "SOL PANIC: arith OAdd: bad operands (1,x)" |
| the same with `SOL_NOTYPES=1` | the same panic |

- An earlier review found that under `notypes` Sol also accepts some linearity
  mistakes that it otherwise refuses, such as a local function that uses its
  linear parameter twice. That was not rerun for this page.

### 2.9 Module lookup by name

`BaseHost.rowFn : Int -> Int -> a` (`core/prelude.fpr:45`) sits under
`Mod.resolve` (`core/prelude.fpr:82-87`, exported at line 140), `Mod.findAt`
(`core/prelude.fpr:91-94`, line 139), and `Mod.find` (`core/prelude.fpr:99-100`,
line 138), all of which answer `(Int, a)` through `modHit`. The result takes
whatever type the caller expects. QOS uses this for live reload and loading;
see the QOS review.

## 3. Summary of reach

A user program can reach, without `unsafe`: the `Handle.to*` casts,
`T.untyped`, `awaitReply` and the other reply readers, `handleOwn`,
`handleBox`, `handleAnswer`, the free-result `Sys.*` built-ins (and `device`,
`reg8`, and `reg32` on bare-metal), `BaseHost.rowFn`, `Mod.find`, `Mod.findAt`,
`Mod.resolve`, lowercase constructor fields, and `# sol:notypes`.
`T.unsafeFromInt` and the `handle*` helpers in §2.4 that are marked `unsafe`
need the caller to be marked `unsafe`.

## 4. Boundaries that are typed but decoded at run time

These start from strings or integers, and a typed layer decodes or wraps them.
They are listed so they are not mistaken for untyped APIs.

- `Sys.args` and `Sys.env` return strings. `Decode.infer`
  (`std/decode.fpr:168-171`) gives a string "the type it LOOKS like".
- JSON and TOML parse into a typed value tree and are decoded with `std/decode`.
- `std/wire.fpr` codecs are made by the compiler.
- `std/os.fpr` file descriptors and sockets are plain `Int`. Its header calls
  the module "the seam under" `std/file` and the other typed modules.
- `sol/lib/web.sol` calls itself "LEGACY: the untyped record view vocabulary.
  Superseded by lib/ui.sol".

## 5. Options and questions for Jack

These are suggestions for discussion, not decisions. Nothing here has been changed.

1. **`Handle.to*`:** should calling them outside std, the prelude and modules
   marked `unsafe` be refused or warned about, as the comment already says
   "programs use std/typedactor instead"?
2. **`T.untyped`:** should it need `unsafe`, like `T.unsafeFromInt`, or stay as
   it is because `AnyActor` makes the loss of type visible?
3. **Reply readers:** should `awaitReply` and `awaitReplyUntil` tie `r` to the
   service, or be marked deprecated like `sendAwait` and `awaitFrom`?
4. **Free-result built-ins:** should `Sys.actInfo`, `Sys.memStats`,
   `Sys.stkStats` and `Sys.poolReset` get concrete result types, and should
   `device` answer a `Device` type?
5. **Lowercase constructor fields:** should a bare lowercase field that the type
   does not declare be refused, warned about, or kept? If kept, should it be
   documented? The answer decides what happens to the std declarations in §2.7.
6. **`notypes`:** retire it, or keep it as the old path, as the SSA plan asks?
7. Should any of these get a conformance case that records today's behaviour,
   so a later change is visible?
