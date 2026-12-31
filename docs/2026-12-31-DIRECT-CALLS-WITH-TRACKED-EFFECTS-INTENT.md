# Direct calls with tracked effects

Kind: intent, 31 December 2026, read against `8f5c30b`. Steps 1 and 2 of §8
(labels in the reports and in contracts) were built later the same day:
[Built-in labels for raw I/O](2026-12-31-IO-LABELS.md). Nothing else proposed
here is built. "Checked" marks what was run on the released 0.24.0 Linux x86-64
toolchain; the rest is read from the source or proposed for the owner.

This page answers [Use effects for IO in Sol scripts](2026-12-30-SOL-EFFECTS-ADOPTION-INTENT.md)
(the adoption page). It keeps that page's findings and library work, and
proposes a different default: **scripts keep calling the host directly, and
the compiler infers what they do.** `perform` and `handle` are for operations
whose meaning the caller should choose.

Related: [effects proposal](2026-12-02-EFFECTS-PROPOSAL.md),
[scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md),
[Q3 purity](2026-12-03-Q3-PURITY-AND-EFFECTS.md),
[mutation classes](2026-12-04-MUTATION-CLASSES-AMENDMENT.md),
[capabilities](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md),
[v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.2.

## 0. In one paragraph

Split the built-in effect `IO` into built-in labels (`IO.Proc`, `IO.Fs`,
`IO.Net`, ...) carried by the primitives. Infer them for every function, show
them in the reports, and check them where a signature declares them. A direct
call needs no handler, because the primitive is its own default. Do not
rewrite direct calls to `perform` across the tree. Keep declared effects for
decisions, substitution and tests. Letting `handle` intercept a direct call
is a later, separate decision.

## 1. The problem

Direct calls are the easy way to write a script, and `|>?` and transactions
make them pleasant. What they lack is a contract that says what a script does.
Named effects supply that, but only for code that was rewritten to use them.
The adoption page counts 1,044 Sol files without effects, 226 of which make
507 direct process calls, and proposes a codemod.

Three things in the tree suggest the rewrite is the wrong place to pay:

- **Most handlers say "do the usual thing".** The adoption page counts 21
  copies of `handle Ops.Process.run`. That is a default being written by hand.
- **Substitution has paid off; recovery is untested.** Dry runs and fixtures
  have real users (the P4 build, `tools/toolchain-elf.sol`, the bundle
  checks). Among the `.sol` files, `Ops.ProcessFailure` and `Ops.FileConflict`
  are handled only in `sol/examples/ops_pipeline.sol`, over mocked tools.
- **The compiler already follows direct calls.** `classesReached` in
  `compiler/Effects.hs` walks from a statement to the primitives it reaches,
  and `solPrimitiveClasses` gives them a mutation class. It does this for
  scripts that never mention effects.

## 2. What the reports say today

Checked. This script has no effects feature and no contracts:

```
build dir = Proc.runNow (ProcessSpec ["true", dir] "" [] "" 5000).
mark dir = writePath "{dir}/ok" "done".
home u = Env.get "HOME".
>! case build "x" of Ok _ -> print "built" | Err e -> print "failed {e}".
> mark "/tmp/lab".
> print "{home Unit}".
```

`fpr sol --effects` prints:

```
  Declared effects: (none)
  Effectful functions: (none)
Mutations:
  statement 1 (`>!`):
    irreversible: Proc.runNow
  statement 2 (`>`):
    txn: writePath
```

So the walk finds the process and the write. Two things are missing:

1. **No function gets a contract.** `build` starts a process and is not
   listed. `IO` is left out of inferred contracts by design (scripts
   amendment §8), because one label for everything says little.
2. **Statement 3 is silent.** It reads the environment and prints. The report
   covers primitives that have a mutation class, and 49 of the 122 names the
   Sol check treats as impure have none, among them `Env.get`, `readPath`,
   `Try.walk`, `print` and `timeNow`.

A declared contract is no sharper. `| effect IO` is accepted for a function
that starts a process, and it would be accepted for one that also deletes
files and opens a socket.

## 3. Proposal: built-in labels

Each impure primitive carries zero or more labels. `IO` stays, and means any
raw I/O, labelled or not.

| Label | Covers | Examples |
| --- | --- | --- |
| `IO.Proc` | child processes, their pipes | `Proc.*`, `Child.*`, `sh`, `shq`, `shNow` |
| `IO.Fs` | files and directories | `readPath`, `writePath`, `rm`, `Try.walk`, `Fs.copyNow`, `Stream.openRead`, `NativeGit.*` |
| `IO.Net` | sockets, HTTP | `Http.*`, `NativeGit.push`, `View.serve` |
| `IO.Env` | what the run was started with | `Env.*`, `Script.args`, `Fs.home`, `Fs.cwd` |
| `IO.Clock` | time | `timeNow`, `sleepMs`, `Sys.uptimeMs` |
| `IO.Console` | the terminal and standard streams | `print`, `log`, `input`, `IO.readLine` |
| `IO.Serial` | serial ports | `Serial.*` |

A primitive may have two: `NativeGit.push` and `Http.download` are `IO.Fs`
and `IO.Net`.

This was tried against the source lists. `solImpurePrimitives`,
`immediateOperations`, `tokenOperations` and `solPrimitiveClasses` hold 130
distinct names between them. The seven labels cover 118. The other 12:

| Names | Label |
| --- | --- |
| `read`, `write` | none, so plain `IO`: the target is decided by the argument (`/dev/sh`, a file, the clock) |
| `use`, `run`, `fuelPreempts` | none, so plain `IO` |
| `Script.exit`, `Plan.record` | none, so plain `IO` |
| `Stream.readChunk`, `readLine`, `readCsv`, `writeChunk` | none, so plain `IO`: a stream may be a file, stdin or a socket. See open question 3 |
| `Defer.run` | those of the work it is given. The mutation report drops that work because it lands after the commit; a label should not, because the function still causes it |

### 3.1 Rules

1. **Inferred for every function without a contract**, by the fixed point the
   scripts amendment already computes for named effects.
2. **Declared means checked.** `| effect IO.Fs` on a function that reaches
   `Proc.runNow` is an error that names the primitive and the path to it, as
   the `IO` message does now.
3. **`IO` covers every label.** A contract that lists `IO` today keeps its
   meaning and still compiles.
4. **An unlabelled primitive needs `IO`.** A label never hides something the
   compiler cannot classify.
5. **No handler is required.** A label that reaches the top of a statement is
   not an unmet requirement. An effect declared with `= Effect { ... }` still
   must be handled.
6. **Labels are orthogonal to mutation classes.** The label says what is
   touched; the class says when it lands and whether it can be undone.
   `writePath` and `writeNow` are both `IO.Fs`, one `txn` and one
   `irreversible`.
7. **Capabilities still grant; labels only report.** A function holding a
   capability coeffect does not declare `IO` today (`tokenOperations`), and
   does not have to declare the label either. The report shows both.
8. **Library exports.** The library rule stays as it is for named effects. A
   label on an undeclared export is a report line, not an error; making it an
   error would break existing libraries. Exports that matter should declare
   theirs, so a changed body cannot widen them silently.

The name `IO.Proc` costs no grammar. Checked: `| effect IO.Proc` parses today
and is refused with "unknown effect 'IO.Proc'".

### 3.2 What a reader would see

Proposed output for the script in §2:

```
  Effectful functions:
    - build | effect IO.Proc (inferred)
    - mark | effect IO.Fs (inferred)
    - home | effect IO.Env (inferred)
```

### 3.3 Where it goes in the code

- `solPrimitiveClasses` becomes one table from a name to its labels and its
  optional class, so that a new primitive is classified in one place. A check
  fails when a name in the impure lists is absent from the table.
- `EffectContract.ecIO :: Bool` becomes "all of `IO`" or a set of labels.
- `ioReach` stops at the first impure primitive it finds. It needs to collect
  labels instead, still visiting each helper once.
- Nothing is lowered, so bytecode and run-time cost do not change. An
  inferred label is not written into a signature, so it does not change a
  module hash; a declared one does, as any contract does.

Sol first. The native set (`impureViewPrimitives`) is mostly memory, CPU and
actor primitives, which these labels do not describe. They stay plain `IO`.

## 4. Which mechanism for what

| Situation | Use |
| --- | --- |
| Ordinary script work | a direct call |
| A failure that stops the chain or is passed up | `Result` and `\|>?` |
| The failing code can carry on, but only the caller knows how: retry, skip, replace | `perform` a decision |
| The same body must run live, dry and on a fixture | a declared effect for those operations |
| Configuration or a handle needed several calls deep | a coeffect |
| A limit on what code may reach | a capability |
| Undoing work | the transaction, or a `compensable` operation |
| Carrying on after a crash | `stage` and `--resume` |

`|>?` and handlers are close relatives: an exiting handler is already lowered
to a tagged `Result`. What a handler adds is an answer at the point of
failure, without unwinding. If nobody would answer differently, use a
`Result`.

"Resume" means two things here. A handler resumes a `perform` inside one run.
`--resume` continues a later run from a journal. Handlers do not give the
second.

### 4.1 What tracking does not promise

Added later on 31 December, after #259 was merged. Three questions are easy
to run together:

| Question | Answered by |
| --- | --- |
| **Tracked.** What does this touch? | the inferred labels of §3 |
| **Free of interference.** Can someone else's action break mine? | how the operation behaves: append only, one owner, a transaction |
| **Correct.** Is this what was meant? | preconditions, postconditions, tests |

A label answers only the first. Safety comes from the operation, not from its
label. Logging to a service actor is safe to call directly because one actor
owns the log, a message arrives whole, and the caller never reads it back.
`IO.Console` or `IO.Fs` on the caller says none of that.

A value that changes between a read and a write is the second question, not
the third: it can be ruled out without knowing what the program is for.
Checked on 0.24.0, with another process writing `other` to a file that holds
`0`, while the script sleeps between its read and its write of
`"{value}+script"`:

| Script | Result |
| --- | --- |
| `>` with `readPath`, `writePath` | conflict found, statement run again, file holds `other+script` |
| the same, with a `print` before the write | conflict found, retry refused because of the `print`, exit 1, file holds `other` |
| `>!` with `readNow`, `writeNow` | no message, exit 0, file holds `0+script`: the other write is lost |

`--effects` on the third script lists `readNow` and `writeNow` and has nothing
to say about the pair. Labels would add `IO.Fs` and still say nothing.

**Proposed, for decision (question 6):** an operation may also declare how it
meets other actions on the same thing.

| Kind | Meaning | Examples |
| --- | --- | --- |
| `append` | adds, and reads nothing back; safe to call directly | a log service, `appendNow`, a metric |
| `read` | safe alone; the answer may be out of date when it is used | `readNow`, `Try.stat` |
| `replace` | safe alone; loses an update if the new value came from a `read` | `writeNow` |
| `update` | reads and writes as one step | proposed: `update path f` |

This is a different axis from the mutation class, which says when an action
lands and whether it can be undone. The checker could accept `append` in
silence and **warn** where a `read` flows into a `replace` outside a
transaction. A warning, not an error and not a proof: whether two paths name
the same file is often unknown, and a single-user script may not care. The
stronger help is a library where `update` is the easy call.

`append` has limits of its own, and its documentation should state them:

- **Order.** Entries from different actors land in some order. One event sent
  as two messages can have another actor's entry between them.
- **Delivery.** `send` never waits, and answers `Err "mailbox full"` or
  `Err "dead actor"`. An audit trail has to look at that answer. Even `Ok`
  means queued, not written.
- **Files.** `appendNow` on a file with several writers is `append` only if
  the host adds each entry in one step. That has not been checked here.

So: labels say what a function may do, the kind of each operation says which
combinations are safe, and contracts say whether the result is right.

## 5. Recovery: perform the decision, not the operation

`Ops.runWithRetry` performs both `Process.run` and `ProcessFailure.resolve`,
so a script that only wants to choose a retry policy must also handle the
process. The two can be separated with what ships today. Checked on 0.24.0:

```
OnFail = Effect { decide : Failed -> Decision | observe }.

tryRun : Int -> (left : Int | left >= 1 and measure left) -> List String -> Result String String
  | effect OnFail, IO .
tryRun n left argv = case Proc.runNow (ProcessSpec argv "" [] "" 5000) of
    Ok (ProcessResult 0 out _) -> Ok out
  | Ok (ProcessResult code _ err) ->
      if left <= 1 then Err "exit {code}: {err}"
      else (case perform OnFail.decide { attempt = n, code = code } of
          Again -> tryRun (n + 1) (left - 1) argv
        | GiveUp -> Err "gave up after {n}")
  | Err e -> Err (str e).

>! handle OnFail.decide f -> (if f.attempt < 3 then Again else GiveUp)
   in { print "{tryRun 1 5 flaky}" }.
```

A command that succeeds on its third attempt gives `Ok done`. The same
function under `OnFail.decide _ -> GiveUp` stops after one. With §3 the
contract would read `| effect OnFail, IO.Proc`.

Proposed: add a direct form of `runWithRetry` to `ops.sol` with this shape,
and keep the current one for scripts that also substitute `Process`.

This is still unproven on real work. A plain function argument
(`Failed -> Decision`) does the same job when there is one level between the
policy and the failure. The effect earns its place only when the decision
crosses several functions that should not mention it. §8 has a trial, with a
result that would count against handlers.

## 6. Later: `handle` over a direct call

With labels in place, a handler could intercept the primitive itself:

```
# proposed, not current syntax, and not part of the first step
>! handle IO.Proc.run spec -> showCommand spec in { publish "build" }.
```

An unchanged script would then get a dry run. It is attractive and it is the
riskiest part, so it needs its own decision. What has to be settled:

- **Names must stay true.** `Proc.runNow` under a dry-run handler does not run
  now. Interception needs neutral operation names, and the reports have to
  show what is intercepted and where.
- **Which calls count.** Several primitives start a process. A handler for
  one that misses `sh` gives a dry run that acts on the world. Either one
  operation sits under all of them, or an incomplete handler is refused.
- **Questions and actions differ.** The adoption page's finding 2 stands: a
  dry run that answers a query with a made-up success gives wrong answers.
- **Handlers bind lexically.** Functions between the handler and the call
  would need the hidden handler argument. Compiling a second copy only for
  code under such a handler would leave other direct calls free, but costs
  code size and has not been designed.
- **Library code would become interceptable** without its author choosing
  that. A declared effect is an invitation; a direct call is not.

Until then, a script that wants a dry run declares an effect, as the P4 build
does.

## 7. What changes in the adoption page

| Adoption page | Here |
| --- | --- |
| §1 standard effect set, `Process.query`, live wrapper | Keep, for scripts that substitute. The wrapper removes the 21 copies |
| §2 dry-run handler, §3 mock and record handlers | Keep |
| §4 coeffects for configuration, one switch rule | Keep. `Env.switch` helps as a direct call as well |
| §5 effects stay opt-in, criteria for leaving experimental | Keep, except criterion 3 (rewrite direct calls, or list the ones that stay) |
| §6 codemod of direct `Proc.*` and `sh` to `perform` | **Drop.** Port a script when it gains a dry run, a fixture or a policy |
| Open question 6, `IO` in mixed contracts | Answered by §3: the contract says which I/O |

Performance is not the reason. The adoption page measured a handled process
call within 2% of a direct one. The reason is that the rewrite adds an effect
declaration, a `perform` and a handler to learn something the compiler can
infer.

This also matches how scripts are written: a function calls the standard
library, and the compiler works out what that means.

## 8. Plan

1. **Labels in the reports.** The table, inference, and `--effects` /
   `--requirements` output. No program is newly accepted or refused.
2. **Labels in contracts.** `| effect IO.Fs` is checked. Only signatures
   refused today are affected.
3. **`ops.sol`.** The live wrapper and `Process.query` from the adoption page,
   and the direct `runWithRetry` of §5.
4. **Recovery trial.** Port one script that really fails in the field, such as
   a board flash or a release download, twice: with a decision effect, and
   with a `Result` and a policy argument. Compare signatures touched, lines,
   and what a reader has to know. If the effect version is not clearly better,
   keep handlers for substitution and tests, and stop extending recovery.
5. **Decide on §6** with the experience from steps 1 to 4.

### Acceptance for steps 1 and 2

- The script in §2 lists `IO.Proc`, `IO.Fs` and `IO.Env` on its three
  functions, with no contract written.
- A check fails when a primitive in the impure lists is missing from the
  table.
- Every contract in the tree that lists `IO` still compiles unchanged.
- `| effect IO.Fs` on a function that reaches `Proc.runNow` through two
  helpers is refused, naming the primitive and the path.
- A function that calls `write` with a computed target needs `IO`; `IO.Fs` is
  refused.
- `Defer.run` around `Proc.runNow` reports `IO.Proc`.
- The bytecode of the Sol examples is unchanged.

## 9. Limits

- `IO.Proc` does not say which command runs. A file changed by a child process
  is not reported as `IO.Fs`. Only capabilities and a sandbox limit that.
- Labels do not rule out interference or a wrong result (§4.1).
- Labels say what a function may do on some path, not what a run did.
  `--trace` answers the second.
- Seven labels are a judgement. Splitting one later would leave old contracts
  valid only if the old name still covers both halves, as `IO` does here.

## 10. Open questions for the owner

1. **Freeze.** The 8 December amendment freezes `IO` at 1.0-rel and keeps
   named effects experimental. Are the labels part of the frozen `IO`, or
   experimental? Recommended: experimental, shown in reports for every
   script, and declarable only with the `effects` feature. (Checked:
   `| effect IO` needs no feature today.)
2. **Read and write.** Should `IO.Fs` split into reading and writing? The
   mutation classes already separate most of it. Recommended: no, and give the
   unclassified reads the class `observe` or `txn` instead.
3. **Streams.** Leave `Stream.readChunk` and its relatives as plain `IO`, or
   take the label from the function that opened the stream? Plain `IO` makes
   any script that streams a file hard to label.
4. **Libraries.** Is a report line enough for an unlabelled export (rule 8),
   or should `sol/lib` declare its labels first, as a trial?
5. **Interception.** Is §6 wanted at all, or is a declared effect the right
   price for a dry run?
6. **Interference.** Should operations declare `append`, `read`, `replace` or
   `update` (§4.1), with a warning for a `read` that feeds a `replace` outside
   a transaction? Recommended: write `update` for files first, since it helps
   without any checker work, and count how many scripts have the pattern
   before building the warning.
