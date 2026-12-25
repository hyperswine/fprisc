# Faults found by the generated suites

25 December 2026 · Record of work. Every fault below was in the released 0.24.0 unless
the text says otherwise, and is fixed. To be sure, the cases were run with that release;
for the board and library tests its sources were compared.

The [semantic property tests](2026-12-24-SEMANTIC-PROPERTIES.md) and the
[actor check](2026-12-25-ACTOR-SCENARIOS.md) work out answers without the compiler.
Building them, and checking what they said, turned up the faults on this page. The
last column names the test that fails when one comes back. `case` is a pair in
`tests/conformance`, which both hosts run.

If a program worked around one of these, the workaround still works.

## Wrong answers

| What happened | Where | Held by |
| --- | --- | --- |
| A `case` arm with `when` whose guard failed gave the arms after it the failed arm's names. | native, Sol | case `case-guards` |
| `exit` inside a local function or a lambda ended only that function, and the handler went on with its answer. It is refused now. | native, Sol | case `exit-local-function` |
| `and`, `or` or a fallen-through guard beside an operation whose handler exits ran the side that is not needed. | native, Sol | case `exit-paths` |
| A precondition on a float was taken as proved from a comparison that had failed. With NaN it is false, and the check was gone. | native, Sol | case `precond-float-nan` |
| An index, a length or a count past the machine's word was read by its low bits: `Vector.get`, `!`, `String.at` could print a memory address, Sol's `Vector.Lin.get (2^64) v` answered element 0. | native, Sol | case `int-large-positions` |
| Sol remembers the answers of recursive functions, and kept only the low 64 bits of each argument. | Sol | case `int-large-remembered` |
| `BITSET`, `BITCLEAR`, `BITTEST` and `BITMASK` were wrong past bit 61. | native, Sol | case `int-bits` |
| Rotations and `I64.fromParts` by an `Int` outside the machine word used the address of its cell. | native | `tests/std/exact-int-bits` |
| `F64.ofInt` and `F32.ofInt` could answer the neighbour of the nearest float. | native, Sol | case `int-to-float` |
| `Math.round` could answer the neighbour of the right number, `Math.absF` left minus zero. | std | case `float-rounding` |
| `Math.gcd` gave up after 128 steps, so numbers of about 66 digits could get a wrong divisor. | std | `tests/shared/traversals` |

## Programs that ended, or never did

| What happened | Where | Held by |
| --- | --- | --- |
| A hash map with a sixteen-way node that was sent to another actor corrupted memory on RV32. | RV32 | `tests/baremetal/map_send` |
| After 12.4 days of uptime no timeout fired any more, and `Sys.uptimeMs` then ended the program. `Sys.mtime` wrapped after 107 seconds, `Sys.timeUs` after 18 minutes. | RV32 | `tests/baremetal/late_clock` |
| `I64.hi` and `I64.lo` ended the program for halves of 2^30 and more. | RV32 | `tests/baremetal/map_send` |
| A large index ended the whole program where it should end the actor that asked. | native | case `int-large-positions` |
| A store in the binary format took a number of 2^62 or more, answered `Ok`, and could not be opened again. Files with numbers below 2^70 open now. | std | `tests/std/kvwire` |
| A request body with a number of a million digits kept a server busy for minutes, and in the binary format for more than a quarter of an hour. | std | `tests/shared/json`, `tests/shared/wire-numbers` |
| The compiler took all memory for a map over a linear vector of pairs or records whose callback names its locals often: 22 lines like `b = a + a` were enough. | native | case `vector-map-shared-work` |
| The compiler stopped with an error of its own (`BId 7 is unreachable`) for a loop that tests `n < 9 or yes 1` once `yes` was written in place. | native | case `test-both-sides-constant` |

## Right programs that were refused

| What happened | Where | Held by |
| --- | --- | --- |
| A handler's arm that performs an operation whose own handler exits. | native, Sol | case `exit-from-handler-arm` |
| A callback that handles its effects itself, given to a function that wants a pure one. | native, Sol | case `pure-callback-handles` |
| A precondition that is false in a branch that can never run. | native, Sol | case `precond-dead-branch` |
| A type of a module that holds a record of that module. | Sol | case `module-record-fields` |
| A module that imports under the name of a builtin type, as `Result = use "std/result".` in the library's own header, and names that type in a signature. Sol read the type as the module's: "The types Mod.Result and Result do not match". | Sol | case `import-named-as-builtin-type` |

## Actors

| What happened | Where | Held by |
| --- | --- | --- |
| A caller could take another message from the service for the answer, at the wrong type. A program with no `unsafe` code crashed. The same held for `ask`, `T.aside`, `T.tidy` and answers that came late. | native, Sol | cases `typed-actor-answers`, `typed-actor-late-answers`, `typed-actor-answer-behind` |
| One sender's messages arrived out of order when an actor had more than seven senders and one of them ended. | native | case `actor-one-sender-order` |
| With several cores a stopped actor was reported ended and then heard from again. | native | case `actor-stopped-is-silent` |
| A stop that came after an actor's end replaced the reason it had ended with. | native | case `actor-end-reason-stays` |
| An actor that stopped itself left no reason. | native | case `actor-stops-itself` |
| An actor that stopped itself went on when another core stopped it at that moment. | native | case `actor-stops-itself-twice` |
| An actor that failed left no reason in Sol, so a supervisor took it for one that had finished. | Sol | case `actor-end-reason` |
| A request passed on by an actor that was stopped halfway could leave its caller waiting for good. Each `T.answerAside` whose caller had ended left an actor behind. | std | case `typed-actor-pass-on-late` |
| A new actor's share of the processor was never set: it had what was left in the memory it got. | native | no test of its own |

## Messages

| What happened | Held by |
| --- | --- |
| An element type that nothing says was refused with a message about something else. | `refusal-streams` |
| Failures and refusals named a module's function with the hash of the module, and in Sol with the importer's alias: a program that reads why an actor ended got two different texts. | cases `messages-name-functions`, `messages-name-effects`, `messages-name-types` |
| Failures of five operations used names that no program can contain any more: `charAt`, `chr`, `strcat`, `strlen`, `substr`. | case `int-large-positions` |
| The refusal of an index that must miss said the opposite of what is needed: `(!) requires (index 7 out of bounds for length 2)`. | case `precond-index-refuted`, `sol-preconds` |
| Of many failures in a row the console leaves some out. It said so among the program's own output. | case `many-failures-output` |
| A signature could name a type its module does not declare (`T.Actor Int`; `Actor` is the prelude's). The refusal came later and said that `Actor` and `Actor@…` do not match. | case `unknown-module-type` |

Faults in the files of `std/kvlog`, found while its transactions were built, are on
[that page](2026-12-24-DURABLE-TRANSACTIONS.md).

## Known, and not fixed

- **An actor that has ended keeps about 850 bytes** on native hosts and boards with more
  than one core, for ever: its name must stay known as dead. A service that starts an
  actor for each request leaks at that rate.
- **`Sys.harts` does not exist in Sol,** and `spawnOn` ignores its hart there.
- **The debug switch `FPR_LAYOUT_CHECK=1`** stops every program that starts an actor.
- **A codec is written out at every place that names it.** Give it a name once.
- **`str` of a very long number is quadratic:** a million digits take about 14 seconds.
- **`T.callWithin` starts an actor for each call.** With marked answers it could do without.
