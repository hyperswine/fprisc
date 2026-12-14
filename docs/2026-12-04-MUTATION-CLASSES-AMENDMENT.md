# Mutation classes: typed control of how Sol scripts change the world (amendment)

4 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md) (§16.6,
"External operations") and to
[each statement is a transaction](2026-11-26-SOL-PROGRESSIVE-COMMITS.md).
When first written, nothing here was decided and nothing changed code. Later
the same day §12.10 records decisions and stage 1 was built. It uses the
declaration syntax of the [syntax amendment](2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
(PR #145) and the capability tokens of the
[capabilities amendment](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md)
(PR #144).

**Revised the same day in [§12](#12-revision-4-december-after-a-review-against-the-code).**
§12 replaces the class order of §4, the deferring handler of §5.2, the
default key of §5.4, the conditional rows of §3.1, the grant modes of §6 and
the `--plan` of §8, and stages the work. Read §0 to §3 for the idea and §12
for what is proposed to be built.

**Status (8 December 2026):** mutation classes are part of the named effects
surface, which the [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.2
keeps **explicitly experimental** through 1.0-rel. They are not a 1.0 freeze
item. Stages 2–3 remain unbuilt as this page already records.

## 0. In one paragraph

Every operation that changes or observes the world gets a **mutation class**:
transactional, deferred, compensable, irreversible, or an immediate
observation. The class is declared on primitives and on effect operations,
and tracked in contracts like any other effect. The existing compile-time
rule ("a `>` statement may not reach a realtime operation", checked against
the fixed `immediateOperations` list) becomes a rule about classes that also
covers library effects and handlers. Handlers can then choose *when* an
operation lands (now, after commit, recorded into a plan) instead of only
*how*. Capabilities still say *what* may be touched; the class says *how the
change lands and whether it can be undone*. `unsafe` stays narrow.

## 1. What exists

- **Each statement is a transaction** (26 November). `> e.` commits on its
  own, re-runs on a commit conflict, and refuses realtime operations at
  compile time by reachability from the statement. `>! e.` allows them, and
  is never retried.
- **The realtime list** is `immediateOperations` in `sol-vm/Sol/Main.hs`:
  the five `*Now` wrappers, immediate streams, `Http.request`/`download`,
  `Proc.runNow`/`streamNow`/`inheritNow`/`pipeline`/`start`,
  `Fs.copyNow`/`copyPublishNow`/`renameNow`, `Env.set`/`unset`,
  `NativeGit.push`/`commitNow`.
- **Deferred and replayable primitives** exist: `Proc.afterCommit`,
  `Proc.later`, `NativeGit.afterCommit`, `NativeArchive.afterCommit`,
  `Proc.query`, `Proc.queryReplayable` (`sol-vm/Sol/Hal.hs`).
- **The `Deferred a` design** (September) for effects outside the file
  transaction, whose results are not available until commit.
- **Stage journals and `sol --resume`** (Milestone 6) skip stages that
  finished.
- **The proposal's §16.6** already says external operations may be
  "compensated where supported" or "recorded as irreversible", and that Sol
  "should report the difference between guaranteed rollback and best-effort
  compensation". Nothing implements that distinction yet.

## 2. The gaps

1. **The check knows primitives, not meaning.** A library effect
   (`Ops.Process.run`) is caught only because its live handler happens to
   reach `Proc.runNow`. The contract `| effect Ops.Process` says nothing
   about whether running a process is a query or a push, and a dry-run
   handler of the same effect is treated the same way as the live one.
2. **Only one escape: `>!`.** An irreversible operation that does not need
   to happen *now* (a notification, a push after a successful build) still
   forces the whole statement to `>!`, losing retry on conflict.
3. **No compensation.** `git add` / `git reset`, `mkdir` / `rmdir`, a
   rename and its reverse: none can be declared as undoable, so all count as
   irreversible.
4. **Deferred results are not typed.** "Deferring works whenever an
   effect's result isn't needed by a later step" is a convention.
5. **Resume can repeat side effects.** `>!` is never retried, but
   `--resume` re-runs a stage that did not finish, including irreversible
   operations it completed before failing.
6. **Reports do not say how changes land.** `--requirements` and the exit
   summary cannot yet say "pushes to github.com (irreversible, stage
   Publish)" as opposed to "writes under build/ (transactional)".

## 3. The classes

| Class | Meaning | Allowed in `>` | Allowed in `>!` |
|---|---|---|---|
| `txn` | buffered, atomic, rolled back on abort | yes | yes |
| `deferred` | runs after this statement commits; result is `Deferred a` | yes | yes |
| `observe` | reads the world now, changes nothing (an immediate read, a GET, a query) | only replayable: recorded and replayed if the statement re-runs | yes |
| `compensable (undo)` | happens now, with a declared inverse the runtime runs in reverse order on abort or before a re-run | yes, with a warning that compensation is best-effort | yes |
| `irreversible` | happens now and cannot be undone | **no**: route it through a handler (§5.2) | yes; journalled with a key (§5.4) |

An operation with no declared class is treated as `irreversible` and
appears as `IO` in contracts, as raw I/O does today.

### 3.1 Classifying today's primitives

| Primitive | Class |
|---|---|
| `writePath`, `remove`, transactional file twins | `txn` |
| `Proc.afterCommit`, `Proc.later`, `NativeGit.afterCommit`, `NativeArchive.afterCommit` | `deferred` |
| `Proc.query`, `Proc.queryReplayable`, `readNow`, `readLineNow`, `IO.readLine`, `Stream.openRead`, `Stream.stdin`, `Sha256.stream`, `Http.request` with `GET`/`HEAD` | `observe` |
| `Env.set` / `Env.unset` (process-local) | `compensable` (restore previous value) |
| `Fs.copyNow` | `compensable` (remove the copy, when the target did not exist) |
| `Fs.renameNow` | `compensable` (rename back, when the source path is still free) |
| `NativeGit.commitNow` | `compensable` (`reset --soft` to the previous head), open point §11.2 |
| `writeNow`, `appendNow`, `shNow`, `Stream.openWrite`, `Fs.copyPublishNow` | `irreversible` |
| `Proc.runNow` / `streamNow` / `inheritNow` / `pipeline` / `start` | `irreversible` unless a capability mode says otherwise (§6) |
| `Http.request` with other methods, `Http.download` over an existing file, `Serial.write`, `NativeGit.push` | `irreversible` |

`compensable` entries are conditional: the inverse is only declared where it
is exact (a copy onto a path that did not exist is undone by removing it; a
copy that replaced a file is not). Where the condition fails at run time,
the operation is reported and treated as irreversible.

## 4. Declaring classes on effect operations

On the operation, after its type:

```
Git = Effect {
  status : Unit -> String              | observe,
  add    : String -> Unit              | compensable (unstage),
  commit : String -> Unit              | compensable (uncommit),
  push   : String -> Result Unit Err   | irreversible
}.
```

`compensable (op)` names another operation of the same effect that undoes it
and takes the same argument (or the operation's result, if it returns a
token). An operation with no class is `irreversible`.

A handler must implement each operation with code of the same class or a
weaker one: `txn` < `deferred` < `observe` < `compensable` < `irreversible`.
A handler that implements `status` by running `git push` is refused. The
live handler may be stronger than the dry-run handler, never the other way
round. This is what makes the class in the contract trustworthy.

## 5. Checker rules

### 5.1 The statement rule, generalised

The current rule refuses a `>` statement that reaches a name in
`immediateOperations`. The new rule refuses a `>` statement whose contract,
after handlers, still contains an unhandled `irreversible` operation, or an
`observe` operation that is not replayable. `immediateOperations` becomes the
classification table of §3.1. Scripts that pass today still pass: every name
on today's list is `observe` or `irreversible`, and `>!` still allows both.

### 5.2 Handlers choose when

Inside a `>` statement, a handler for an `irreversible` operation must change
when it lands, using one of three library forms:

```
handle Git.push remote -> Defer.run (fn _ -> Git.push remote)     -- after commit; Deferred (Result Unit Err)
     | Git.push remote -> Plan.record "git push {remote}" Unit    -- recorded, not run (dry run / --plan)
     | Git.push remote -> exit (Refused "push needs >!")
in { publish Unit }
```

`Defer.run` turns the operation into `deferred`, so the statement keeps
retry-on-conflict and the push happens only if the statement commits. This
closes gap 2: a build-then-publish statement no longer has to be `>!`
because of one final push.

### 5.3 `Deferred a` is opaque until commit

The value of a deferred operation has type `Deferred a`. Inside the
statement it can be passed along, stored in the statement's result, or
inspected by a later statement (which runs after the commit), but not
matched on. `x = > … Defer.run …` gives later statements `x : a` once the
commit and the deferred work have run. Gap 4 becomes a type rule, and
"plan first, then execute" (§5.2's `Plan.record`) is sound: the plan cannot
have depended on a result it did not have.

### 5.4 Irreversible operations under `>!` are keyed

`>!` statements are never retried, but `--resume` re-runs a stage that did
not finish. An `irreversible` operation inside a `>!` stage is therefore
journalled: the stage journal records a key and the outcome when it
completes, and on resume a completed key returns its recorded outcome
instead of running again. The key defaults to the operation, its effect
and its arguments; `Stage.once "push main" (fn _ -> …)` gives an explicit
one where arguments are not a good identity. Gap 5 closes: `appendNow`
running twice on resume, as `SOL_FORCE_RETRY` showed for the old model,
cannot happen for a journalled operation.

### 5.5 Compensation order

`compensable` operations in a statement are recorded with their inverse. On
abort, or before a `>` statement re-runs on conflict, the inverses run in
reverse order, after the file transaction has rolled back. A failing inverse
is reported, and the statement fails rather than re-running; the report says
which compensation failed and what is left. This is the "best-effort
compensation" §16.6 asks Sol to report distinctly from guaranteed rollback.

## 6. With capabilities

Capabilities and classes are two separate axes:

- **The capability says what, and in which mode.** A grant may carry a
  mode that caps the class: `--allow proc=git:observe` permits a derivation
  of `Cap.Proc` that only accepts `observe` operations (`git status`,
  `git rev-parse`), while `--allow proc=git` allows any class.
  `Cap.readOnly` on `Cap.Fs` already caps file access at `observe`.
- **The class says when and whether it can be undone.** It is declared on
  the operation.

Together they make `--requirements` a reviewable statement of what a run
will do:

```
capabilities and mutations:
  github.com   net    irreversible  (stage Publish, >!, journalled)
  git          proc   compensable   add, commit   (stage Stage, >)
  build/       fs     txn           writes        (stages Compile, Link)
  ssh-keygen   proc   observe       sign, verify  (stage Sign, >)
```

## 7. Where `unsafe` fits

`unsafe` keeps its current meaning: breaking a guarantee the language
provides. Under this amendment it is needed for exactly three things:

1. forging a capability (capabilities amendment);
2. declaring a class stronger than the code actually provides: a
   `compensable` declaration whose inverse is not exact, or an `observe`
   operation that changes something. A handler that does this must be in an
   `unsafe` file, so the false claim is visible in review;
3. writing to Sol's own journal, lock or redo files, which would break
   crash-atomicity.

Ordinary irreversible operations do not need `unsafe`. They need `>!` or a
handler from §5.2, which is the right amount of ceremony: requiring
`unsafe` for every push would make the word routine and therefore
meaningless.

## 8. Reports and runtime

- **`--effects` and `--requirements`** show each statement's classes after
  handlers (§6).
- **The exit summary** "NOT atomic overall: N realtime escape(s)" splits
  into counts per class: committed transactionally, deferred and run,
  compensated, irreversible.
- **`--plan`** runs the script with every non-`txn` operation handled by
  `Plan.record` and prints the result. It is exact for scripts whose
  `irreversible` operations sit behind `Defer.run`, and stops at the first
  `>!` statement otherwise, saying so.

## 9. Worked examples

These use the declaration syntax of PR #145 and the capability tokens of
PR #144. They are modelled on scripts in this repository; none of them runs
today.

### 9.1 Build, then publish, in one retryable statement

Today a final upload or `git push` forces its statement to `>!`, which
loses retry on conflict. With `Defer.run` the upload happens only if the
statement commits:

```
Release = Effect {
  upload : Artifact -> Result Url Err | irreversible
}.

>! stage "Build" { buildAll Unit }.                  -- process runs need immediacy

url = > handle Release.upload a -> Defer.run (fn _ -> Release.upload a)
        in { _ = writePath "dist/index.json" (indexFor (artifacts Unit));   -- txn
             Release.upload (bundle Unit) }.                                -- deferred

> print "published at {url}".                        -- url : Url, after commit
```

If writing `index.json` conflicts, the statement re-runs and nothing has
been uploaded. If it panics, nothing is uploaded. The upload happens once,
after the index has committed. Inside the statement its result is a
`Deferred (Result Url Err)` that cannot be matched on (§5.3); later
statements see `url`.

### 9.2 A git workflow that undoes itself

```
Git = Effect {
  status   : Unit -> String            | observe,
  add      : String -> Unit            | compensable (unstage),
  unstage  : String -> Unit            | compensable (add),
  commit   : String -> Sha             | compensable (uncommit),
  uncommit : Sha -> Unit               | irreversible,
  push     : String -> Result Unit Err | irreversible
}.

> _ = regenerateDocs Unit;                 -- txn writes under docs/
  _ = List.each Git.add (changedDocs Unit);
  sha = Git.commit "docs: regenerate";
  validateDocs sha.                        -- may panic
```

On a panic in `validateDocs`, the file writes roll back, then the runtime
runs `uncommit` and the `unstage`s in reverse order (§5.5). The exit summary
reports "rolled back 3 files, compensated 2 git operations", which tells the
reader this was best-effort compensation and not guaranteed rollback. The
push is a separate decision, in its own `>!` statement or behind
`Defer.run`.

### 9.3 Flashing a board (shaped like `radio_ota.sol`)

Some operations can be neither undone nor deferred. They run in `>!`,
keyed so `--resume` does not repeat them (§5.4):

```
Flash = Effect {
  probe  : Unit -> ChipInfo                      | observe,
  write  : Slot -> Image -> Result Unit FlashErr | irreversible,
  verify : Slot -> Image -> Bool                 | observe
}.
Board = Coeffect Cap.Serial.

info = > Flash.probe Unit.                       -- observe: replayed if this statement re-runs

>! stage "Flash" {
  with (Cap.serial (get Root) port) as Board in
  handle FlashFailure.resolve (VerifyMismatch _) -> RetryWith lowerBaud
       | FlashFailure.resolve _                  -> exit (Restore backup)
  in { _ = Stage.once "write slot {slot}" (fn _ -> Flash.write slot img);
       if Flash.verify slot img then Ok Unit else perform FlashFailure.resolve (VerifyMismatch slot) }
}.
```

If the run dies after the write and before verify, `sol --resume` returns
the recorded outcome of `write slot 1` instead of flashing again, then
continues with verify. `--requirements` lists
`serial /dev/ttyACM0 · irreversible · stage Flash · journalled` before
anything runs.

### 9.4 The same script as a plan

A script whose irreversible operations sit behind `Defer.run` can be
previewed exactly (§8):

```
$ sol --plan release.sol
statement 2 (>):
  txn         write dist/index.json  (2.1 KB)
  deferred    Release.upload bundle-0.18.2.tar.zst
statement 3 (>):
  print
nothing irreversible runs before commit
```

`Plan.record` handles every operation that is not `txn`. Because deferred
results cannot be inspected before commit, the plan cannot have skipped a
branch that depended on one. For §9.3, `--plan` stops at the `>!` stage and
says so.

### 9.5 What the checker refuses

```
> _ = writePath "dist/index.json" idx;
  Release.upload b.
-- statement 2 (`>`) performs irreversible 'Release.upload' (via 'publish');
--   defer it (Defer.run), record it (Plan.record), or write the statement `>!`

-- with Release declared as  upload : Artifact -> Result Url Err | observe
DryRelease = Struct Release { upload = fn a -> Http.post endpoint (body a) }
-- 'DryRelease.upload' implements 'observe' operation 'Release.upload'
--   with irreversible 'Http.post' (§4)

> st = Git.status Unit; report st.          -- accepted: observe, recorded and replayed on re-run

> Proc.runNow (ProcessSpec ["rm","-rf","out"] "" [] "" 0).
-- 'Proc.runNow' is unclassified (IO), so irreversible: use `>!`, or a classified effect
```

The common shape: transactional work in `>`; what can be deferred or
compensated, deferred or compensated; what cannot, isolated in keyed `>!`
stages; and `--plan`, `--requirements` and the exit summary describing
exactly that.

## 10. Changes to existing documents

- **Effects proposal §16.6:** the five external-operation options become
  the classes of §3, with compensation and irreversibility reported
  separately (§5.5, §8).
- **Each statement is a transaction, rules 4 and 5:** the realtime list
  becomes the classification table, and the statement rule is stated in
  terms of classes after handlers (§5.1).
- **Declaration syntax amendment:** operation fields may carry a class
  clause after their type (§4).
- **Capabilities amendment:** grants may carry a class cap (§6).

## 11. Open points for the owner

1. **Compensable in `>`.** Allow it with a warning (proposed), or only in
   `>!`? Allowing it keeps `git add`/`commit` style statements retryable;
   the cost is that compensation can fail.
2. **`NativeGit.commitNow` as compensable.** `reset --soft` to the previous
   head is exact only if nothing else moved the branch meanwhile. Declare it
   compensable with a run-time check, or irreversible?
3. **Default key for journalled operations.** The operation plus its
   arguments (proposed), or always an explicit `Stage.once` key?
4. **Observe in `>`.** Record and replay on re-run (proposed, like
   `Proc.queryReplayable`), or refuse outside `>!` as today?
5. **Class caps on grants.** Worth having for processes (`git:observe`), or
   is per-executable granularity enough?

## 12. Implementation sketch

Docs only for this PR. If accepted:

1. Class clauses on effect operations and on the primitive table
   (`immediateOperations` becomes classified), in `compiler/Effects.hs` and
   `sol-vm/Sol/Main.hs`.
2. The handler-class rule (§4) and the generalised statement rule (§5.1).
3. `Defer.run`, `Plan.record` and `Stage.once` in `sol/lib/ops.sol`; the
   journalling of keyed operations in the stage journal (§5.4); the
   compensation log (§5.5).
4. Per-class reporting in `--effects`, `--requirements`, `--plan` and the
   exit summary.
5. First site: `tools/publish-release-index-core.sol` (network, signing and
   transactional writes in one script) or `tools/sol-bundle-stage.sol`,
   with the publish step moved behind `Defer.run` in a `>` statement and the
   remaining irreversible steps keyed under `>!`.

## 12. Revision (4 December, after a review against the code)

The amendment was checked against the tree at `7cc473e0`. The idea holds.
Four parts would not have worked as written, and four pieces of the runtime
that already do part of the job were not counted. This section replaces
those parts. Where it disagrees with §1 to §11, this section is the
proposal.

### 12.1 What the review found

Would not work as written:

1. **§5.2 changes an operation's result type.** `Git.push` returns
   `Result Unit Err`; the handler `Defer.run (fn _ -> Git.push remote)`
   returns `Deferred (Result Unit Err)`. Sol is type-checked, so a body that
   matches on the result of `perform Git.push` no longer checks under that
   handler, and a body that does not match on it today may start to
   tomorrow. `Plan.record "git push {remote}" Unit` has the same fault: it
   returns `Unit` where the operation returns a `Result`.
2. **§4's order is not an order.** `txn < observe` lets a handler implement
   an operation declared "changes nothing" with a file write. `deferred <
   observe` ranks an operation that a `>` statement may always perform below
   one it may not.
3. **Some classes in §3.1 depend on a run-time value.** `Http.request` is
   `observe` only when the method is `GET` or `HEAD`; `Fs.copyNow` is
   `compensable` only when the target does not exist. A checker reads names,
   not arguments. `--allow proc=git:observe` (§6) has the same fault:
   nothing tells `git status` from `git push` by its argument vector.
4. **§5.4's default key drops intended repeats.** Keyed on the operation and
   its arguments, two `appendNow log "retrying"` calls in one stage are one
   call on resume. "Returns its recorded outcome" also assumes the outcome
   can be kept, and the stage journal keeps only plain data
   (`JournalValue` in [sol-vm/Sol/Main.hs](../sol-vm/Sol/Main.hs)).

Already in the runtime, and not counted in §1:

- **`Deferred a` is a type today** (`Deferred a = Type (DeferredToken
  Int).` in the preamble). `Proc.later : ProcessSpec Arg -> Deferred
  ProcessResult` returns one, `Deferred.out`/`trim`/`line`/`field` project
  it without looking inside, `From (Deferred String)` feeds it to a later
  process, and a value from another transaction attempt is refused.
- **Compensation exists for Git.** `NativeGit.commitNow` records a
  `GitUndo` in a saga journal that recovery replays, and an immediate
  operation after it is refused ("immediate pivot after compensable Git
  commit refused; queue it for commit instead", `txMarkPivot` in
  [sol-vm/Sol/TxnState.hs](../sol-vm/Sol/TxnState.hs)).
- **Guarded retry** is the default: a statement that did external work is
  not re-run on a conflict (`txExternal`), unless the work sat inside
  `Script.replayable` or was `Proc.queryReplayable`.
- **`sol --plan` exists** as a report that runs nothing
  (`formatPlanReport` in [compiler/Effects.hs](../compiler/Effects.hs)).

Two corrections of fact: `immediateOperations` is in
[sol-vm/Sol/Main/Statements.hs](../sol-vm/Sol/Main/Statements.hs), not
`Main.hs`; and it also lists the stream chunk and line operations and the
`Serial.*` and `Child.*` sessions, which §3.1 leaves out. They are
`irreversible`, except `Stream.readChunk`/`readLine`/`readCsv`,
`Serial.read`/`expect` and `Child.read`/`expect`/`wait`, which are `observe`.

### 12.2 Which class may implement which (replaces the order in §4)

A class answers two questions: does the operation change the world, and can
the runtime take the change back. There is no single line through the five
answers, so the handler rule is a table. A handler clause for an operation
of the declared class may reach code of the classes marked:

| Declared | pure | `txn` | `deferred` | `observe` | `compensable` | `irreversible` |
|---|---|---|---|---|---|---|
| `txn` | yes | yes | | | | |
| `deferred` | yes | yes | yes | | | |
| `observe` | yes | | | yes | | |
| `compensable` | yes | yes | yes | yes | yes | |
| `irreversible` | yes | yes | yes | yes | yes | yes |

Read by rows: an `observe` operation is never implemented by something that
writes, even transactionally; a `txn` operation is never implemented by
something that reads the world outside the transaction, because that would
stop the statement being retried. "Pure" is what a mock or a dry-run
handler is.

The class of a handler clause is computed the way the statement rule
computes it today: by following top-level references from the clause to
classified primitives, and to effect operations, whose class is the
declared one.

### 12.3 The statement rule stays reachability (clarifies §5.1)

§5.1 speaks of "the statement's contract after handlers". A statement has
no contract; uncontracted code may use any primitive; and an operation left
unhandled at a statement is already an error. So the rule is today's rule
over the classified table:

- A `>` statement may reach `txn` and `deferred` operations freely.
- It may reach `observe` operations on today's terms (§12.6, point 2).
- It may not reach an `irreversible` one. Whether it may reach a
  `compensable` one is the owner's decision (§12.9, point 1).
- A `>!` statement may reach anything.

What classes add is the handler rule of §12.2. Today a `>` statement that
handles `Ops.Process.run` with a mock passes only because the live handler
is not reachable from it. With classes, the declaration says what any
handler of the operation may do, and the refusal can name the operation:

```text
statement 2 (`>`) is a transaction but reaches irreversible operation
Proc.runNow (through the handler of Ops.Process.run): write it `>!`,
handle Ops.Process.run without running it, or use a deferred operation
```

The capability token forms (`Proc.runWith`, `Http.requestWith`,
`Serial.openWith`, `Fs.copyWith` and the others) take the class of the
operation they guard. Until this revision they were missing from the
statement rule, and a `>` statement that reached one failed with a panic
when it got there. They are now refused before anything runs
(`tokenOperations` in `Statements.hs`, group 46 of `tests/EffectsCheck.hs`).

### 12.4 Deferral is declared on the operation (replaces §5.2 and §5.3)

A handler cannot change an operation's result type, so an operation that
may land after the commit says so, in its class and in its type:

```
Git = Effect {
  status    : Unit -> String                        | observe,
  push      : String -> Result Unit Err             | irreversible,
  pushLater : String -> Deferred (Result Unit Err)  | deferred
}.
```

- An operation declared `deferred` must return `Deferred a`. The checker
  refuses the declaration otherwise.
- `Deferred a` is the existing type, widened from process output to any
  value the journal can keep. It stays opaque inside the statement: it can
  be passed on, projected with the `Deferred.*` functions, and returned as
  the statement's result. `x = > ...` gives later statements `x : a`.
- Two library forms build one. `Defer.run (fn _ -> e)` runs `e` after the
  statement commits; `e` may be of any class. `Defer.done v` wraps a value
  that is already known, for a dry-run handler or a test.
- If the deferred work fails, the statement has already committed. That is
  today's rule for `Proc.afterCommit` ("later deferred failure does not
  undo applied files", `docs/SEMANTICS.md`): the run stops there and
  reports it. A later statement that reads `x` sees the `Err`.

This is the pair the primitives already have (`Proc.runNow` and
`Proc.afterCommit`), carried to effects. Gap 2 closes because `publish`
performs `Git.pushLater`, not because a handler bends `Git.push`.

For an `irreversible` operation inside a `>` statement, a handler has two
choices, both of which keep the type:

```
handle Git.push remote -> Plan.record "git push {remote}" (Ok Unit)   -- noted, not run; the stand-in result is written down
     | Git.push remote -> exit (Refused "push needs >!")
in { publish Unit }
```

`Plan.record label v` returns `v`, which must have the operation's result
type, and adds `label` to the run's plan. It is a mock that leaves a note.
A plan made this way is exact only as far as the stand-in is true, and the
report says so by printing the stand-in.

### 12.5 One class per name (replaces the conditional rows of §3.1 and the grant modes of §6)

A name has one class. Where today's primitive is sometimes one thing and
sometimes another, the weaker behaviour gets its own name, which refuses at
run time what it cannot promise:

| Today | Stays | New name | Class of the new name |
|---|---|---|---|
| `Http.request` | `irreversible` | `Http.get`, `Http.head`: the same request with the method fixed | `observe` |
| `Fs.copyNow` | `irreversible` | `Fs.copyNew`: `Err` when the target exists | `compensable` (remove the copy) |
| `Fs.renameNow` | `irreversible` | `Fs.renameNew`: `Err` when the target exists | `compensable` (rename back) |
| `Http.download` | `irreversible` | none: its transactional twin is the answer | |

`Env.set`/`Env.unset` are `compensable` without a condition (restore the
previous value). `NativeGit.commitNow` is `compensable`: that is what the
runtime's saga already does, with its rule that nothing immediate follows
it in the same statement. This settles §10.2.

Grant modes (`--allow proc=git:observe`) are withdrawn. A grant names an
executable, and the runtime cannot classify a process by its arguments. The
class comes from the effect operation whose handler uses the capability;
`--requirements` prints the two side by side, as in §6's table. This
settles §10.5.

### 12.6 Built on what the runtime has (replaces §5.4, §5.5 and part of §8)

1. **Compensation is the Git saga, made general.** One record per
   `compensable` operation, in the statement's saga journal, undone in
   reverse order on abort and by recovery after a crash. The existing pivot
   rule becomes general: once a statement has done a `compensable`
   operation, an `irreversible` one in the same statement is refused,
   because an abort could no longer take the statement back as a whole. A
   failing inverse is reported and the statement fails (§5.5 as written).
2. **Observation keeps today's terms.** An `observe` operation in a `>`
   statement marks the statement as having looked outside, and guarded
   retry then fails on a conflict without re-running it. Inside
   `Script.replayable`, or as `Proc.queryReplayable`, the author accepts
   the repeat and retry stays. No record-and-replay log is added. This
   settles §10.4. The compile-time rule changes in one place: the `observe`
   names on today's list (`readNow`, `Stream.openRead`, `Http.get` and the
   others) become legal in `>`, on the same terms `Proc.query` already has.
3. **Journal keys count occurrences.** Inside a `stage` of a `>!`
   statement, each `irreversible` operation is journalled under the stage,
   the operation, a hash of its arguments, and how many times that triple
   has occurred so far in the stage. Two equal appends are two entries.
   `Stage.once "label" (fn _ -> ...)` gives an explicit key and journals the
   result of the whole function.
4. **Only outcomes the journal can keep.** An operation whose result is not
   plain data (a handle, a function, a linear value) is not journalled
   alone. It must sit inside a `Stage.once` whose result is plain data, or
   the stage is reported as today: "binds a result that the stage journal
   cannot keep; `--resume` will run it again".
5. **The crash window is reported, not guessed.** The journal records
   "started" before the operation and "done" with the outcome after. On
   `--resume`, a done key returns its outcome. A key that started and did
   not finish stops the resume and names the operation; the user re-runs
   with `--resume --redo "KEY"` or `--resume --done "KEY"`, the second only
   for operations that return `Unit` or for a `Stage.once` given a value.
   If the resumed stage asks for a key the journal does not expect next,
   the resume stops: the stage did not replay the same way.
6. **`--plan` keeps its meaning.** It stays the report that runs nothing,
   and gains the class of each operation it lists. Running the script with
   every non-`txn` operation handled by `Plan.record` is a new flag,
   `--dry-run`, and only covers operations reached through effects: a raw
   `irreversible` primitive stops it, as §8 says of `>!`.

### 12.7 Syntax and hashing

`| observe`, `| deferred`, `| txn`, `| compensable (op)` and
`| irreversible` are read only after the type of a field in
`Name = Effect { ... }` and in the keyword form. The words are not
reserved elsewhere. They are part of the `effects` feature. The class is
part of the declaration, so it is part of the file's hash: adding a class
to an operation changes the hash once. An operation with no clause is
`irreversible`, so every existing declaration means what it meant.

`compensable (op)`: `op` is an operation of the same effect that takes the
performed operation's argument and returns `Unit`. The checker refuses a
missing or wrongly typed inverse, and an inverse that is itself
`compensable` or `irreversible`.

### 12.8 Stages (replaces §11)

**Stage 1: classes and the rule.** Small, and changes no script.

1. The class clause in the parser and in `TEffect`.
2. The primitive table: `immediateOperations` and `tokenOperations` become
   one map from name to class, with the rows of §3.1 as corrected in §12.1
   and §12.5 (without the new names).
3. The handler rule of §12.2 and the declaration checks of §12.4 and
   §12.7, in `compiler/Effects.hs`.
4. The statement rule over the map, with the message of §12.3, and
   `observe` names legal in `>`.
5. Classes in `--effects`, `--requirements` and `--plan`; the exit summary
   counts by class.
6. `sol/lib/ops.sol` declares classes on its six effects.

**Stage 2: deferred operations.** `Deferred a` over any journal-kept
value, `Defer.run`, `Defer.done`, `Plan.record`, `--dry-run`. First site:
`tools/publish-release-index-core.sol`, with the publish step as a
deferred operation in a `>` statement.

**Stage 3: undo and resume.** The general saga and pivot rule,
`Fs.copyNew`, `Fs.renameNew`, `Http.get`, `Http.head`, journal keys,
`Stage.once`, the crash-window flags.

Each stage is useful alone. Stage 1 is ready to build. Stages 2 and 3 are
specified here closely enough to estimate; stage 3 needs the decisions
below.

### 12.9 Open points, restated

Settled by this revision: §10.2 (`commitNow` is compensable, as the runtime
has it), §10.3 (occurrence counting, with `Stage.once` for an explicit
key), §10.4 (today's terms, no replay log), §10.5 (no grant modes).

Left for the owner:

1. **Compensable in `>`** (§10.1, stage 3). Proposed: allowed. After every
   inverse succeeds the statement may be re-run on a conflict; if one
   fails it is not. The other choice is `>!` only, which keeps `>`
   statements free of best-effort undo.
2. **The crash window** (§12.6, point 5, stage 3). Proposed: stop and ask.
   The other choice is to run the operation again and say so, which is
   what happens today.
3. **Twin operations for deferral** (§12.4, stage 2). Proposed: a second
   operation (`pushLater`) beside the immediate one. The other choice is
   that an effect offers only the deferred form and a `>!` caller reads the
   value in the next statement.

### 12.10 Decided (4 December)

The owner took the three proposals of §12.9: compensable operations are
allowed in `>`, and the statement may re-run only after every inverse
succeeds; a key that started and did not finish stops `--resume` and asks;
deferral is a second operation beside the immediate one. The revision is
accepted and stage 1 is being built.

## 13. Built: stage 1 (4 December)

**The clause (§12.7).** `name : Type | txn`, `| deferred`, `| observe`,
`| compensable (undo)` and `| irreversible` parse in `Name = Effect { ... }`
and in the keyword form (`effectOp` in
[compiler/Frontend/Parser.hs](../compiler/Frontend/Parser.hs)). The words are
ordinary names everywhere else. The classes of an effect are a declaration
of their own, `TOpClass`, placed last in `STop`
([compiler/Frontend/Syntax.hs](../compiler/Frontend/Syntax.hs)), written
only when an operation has a clause. A file with no clause therefore parses
to exactly what it did, and its hash does not move.

**The table (§12.5, without the new names).** `solPrimitiveClasses` in
[compiler/Effects.hs](../compiler/Effects.hs) gives a class to each Sol
primitive that has one. Two groups have none, and any operation may be
implemented with them: reads through the transaction (`readPath`, `exists`,
`ls`) and console output (`print`). `Env.set`, `Env.unset` and
`NativeGit.commitNow` are `compensable`. A capability token form has the
class of the operation it guards.

**Declaration rules (§12.4, §12.7).** A `deferred` operation must return
`Deferred a`. The inverse named by `compensable (undo)` must be another
operation of the same effect, take the operation's first argument and
nothing else, and return `Unit`.

**The handler rule (§12.2).** `mutationErrors` in `compiler/Effects.hs`
classifies each handler arm by following top-level references to classified
primitives and to performed operations, and refuses what the table does not
allow:

```text
the handler of 'Git.status' reaches writePath (txn): the operation is
declared observe, which may be implemented by pure or observe code
(nothing that writes)
```

It runs in every profile that has effects. A native file has no primitive
table yet, so there only performed operations count.

**The statement rule (§12.3, §12.6 point 2).** A `>` statement may now reach
an `observe` primitive (`readNow`, `readLineNow`, `IO.readLine`, the stream
and session reads, `Sha256.stream`). The run-time guard lets the same names
through (`noteEscape` in [sol-vm/Sol/Escapes.hs](../sol-vm/Sol/Escapes.hs)),
and the statement is marked as having looked outside, so guarded retry fails
on a conflict without re-running it. Everything else on the list is
refused as before, the `compensable` primitives included: their undo is
stage 3.

**Reports (§12.8 item 5).** `sol --requirements`, `--effects` and `--plan`
end with a `Mutations:` section: the classes the script's own effects
declare, then what each statement reaches by class, after its handlers. The
exit summary keeps "NOT atomic overall" for a run that changed something
outside its transaction. A run that only observed gets, under verbose
output, "observed outside the transaction (not a snapshot; a conflict fails
without a re-run)".

**The library (§12.8 item 6).** `sol/lib/ops.sol`: `FileRead` and
`FileWrite` operations are `txn`, `Process.run` is `irreversible`, the two
`resolve` operations are `observe`. `Warning.report` has no clause.

Tests: group 47 of [tests/EffectsCheck.hs](../tests/EffectsCheck.hs).

**Different from §12:**

- §12.7 said an inverse may not itself be `compensable` or `irreversible`.
  That was wrong: undoing a change made now is a change made now. Built: an
  inverse may be of any class except `compensable`.
- §12.3's refusal that names the effect operation is not built. The
  message is the one statements have today.
- `immediateOperations` and `tokenOperations` are still two lists beside
  the table, because the first also feeds the `| effect IO` check. A name
  on a list that the table does not class is refused in `>`, so a gap
  between them fails safe.
- `Proc.pipeline`, `Proc.start` and `Fs.copyPublishNow` are `irreversible`.
  `NativeGit.query` is `observe`.

**Not built:** stages 2 and 3.

## 14. Built: stage 2, deferred work (4 December)

**What deferred work is.** `Defer.run label work` does not call `work`. It
queues it and answers an opaque `Deferred a`. When the statement commits,
the runner runs the queue in order, as immediate work of its own: a second
transaction attempt with the rules of a `>!` statement, never retried
(`runDeferred` in [sol-vm/Sol/VM.hs](../sol-vm/Sol/VM.hs), the commit branch
of `runTxAttempts` in [sol-vm/Sol/Main/Tx.hs](../sol-vm/Sol/Main/Tx.hs)).

- A statement re-run on a conflict starts a new attempt, so what the
  abandoned attempt queued never runs. A statement that aborts runs none.
- If deferred work fails, the statement stays committed, the run stops, and
  the message names the work by its label.
- Deferred work may not queue more deferred work.

**The primitives.**

| Name | Type | |
|---|---|---|
| `Defer.run` | `String -> (Unit -> a) -> Deferred a` | queue `work` under a label |
| `Defer.done` | `a -> Deferred a` | a deferred value that is already known |
| `Defer.value` | `Deferred a -> a` | read a settled value |
| `Plan.record` | `String -> a -> a` | note a step that was not run; answer the stand-in |

**The checks.** `Defer.run` is `deferred`. What its work reaches is not
counted against the statement or against a handler (`withoutDeferredWork`
in [compiler/Effects.hs](../compiler/Effects.hs)), so a `>` statement may
hold `Defer.run "push" (fn _ -> Proc.runNow spec)`, and the handler of a
`deferred` operation may be exactly that. Code beside it that acts at once
is still counted.

**`sol --dry-run`.** Each `>` statement runs and commits nothing. The run
prints what would have landed and the labels of what was deferred:

```text
[sol --dry-run] statement 1 (`>`): would commit 1 effect(s), then run 1 deferred step(s)
  write /work/built.txt
  deferred: git push origin
```

It stops, with exit status 0, at the first `>!` statement and at the first
read of a deferred value, and says which. No stage is marked done. A later
statement sees the disk as it is, not as the earlier statements would have
left it.

**`Plan.record`.** Its notes are kept per attempt, join the run when the
statement commits, and are printed when the run ends, as "planned, not
run:". This happens in an ordinary run too, since a script may choose its
paper handlers itself.

**The example.** [sol/examples/deferred_publish.sol](../sol/examples/deferred_publish.sol):
an effect with an immediate operation and its deferred twin, live handlers
and paper handlers. Tests: group 48 of
[tests/EffectsCheck.hs](../tests/EffectsCheck.hs).

**Different from §12:**

- **Reading the value.** §12.4 said `x = > ...` gives later statements
  `x : a`. A statement's result has the type of its body, and the type
  system has no way to take `Deferred` off it. Built: `x` stays
  `Deferred a`, and a later statement writes `Defer.value x`. The runner
  settles the result when the deferred work has run, so `Defer.value` then
  answers at once. In the statement that made the value, `Defer.value`
  stops the run and says to read it later. This is a run-time check, not a
  type rule.
- **`Defer.run` takes a label.** The plan, the dry run and a failure all
  need a name for the work.
- **Two kinds of `Deferred a`.** `Proc.later` and `NativeGit.headLater`
  still answer the planned-step kind, which the commit journal runs and
  recovers, and which is read with `Deferred.out` inside a plan.
  `Defer.value` refuses it. `Defer.run` work is a closure: it is not in the
  journal, so a crash between the commit and the deferred work loses the
  work. Stage 3's keyed journal is where that closes.
- **`--dry-run` does not install handlers.** §12.6 point 6 had it handle
  every non-`txn` operation with `Plan.record`. A stand-in value cannot be
  made up for an arbitrary result type, so the dry run runs the script's
  own handlers and stops where it cannot go on.
- **First site.** The example, not `tools/publish-release-index-core.sol`:
  that tool signs and uploads a release index, and cannot be run here
  without publishing.

**Not built:** stage 3.

## 15. Built: stage 3, undo and journalled operations (4 December)

Stage 3 of §12.8, in two halves.

**Undo.** Four primitives are `compensable`: they run at once, and the
runtime keeps an inverse for each.

| Primitive | What it does | Its inverse |
|---|---|---|
| `Env.set`, `Env.unset` | change the process environment | restore the earlier value |
| `Fs.copyNew source target cap` | copy to a target that does not exist | remove the target |
| `Fs.renameNew source target` | rename to a target that does not exist | rename back |
| `Proc.runUndoable spec undoSpec` | run a process | run `undoSpec` |

A `>` statement may now reach these. If the statement does not commit
(a panic, an abort, a conflict, a dry run), the inverses run in reverse
order, and then the statement fails or runs again as before. If an inverse
fails, the run stops and says which one: the statement is not retried.
When the statement commits, the inverses are dropped. The exit summary no
longer calls such a run "NOT atomic overall"; that line is kept for
irreversible changes.

`Fs.copyNew` and `Fs.renameNew` answer `Err` when the target exists, so
the inverse never removes something the statement did not make.

Two more `observe` primitives, `Http.get` and `Http.head`, take the same
arguments as `Http.request` and answer `Err` for any other method. They are
legal in `>` on the terms of §12.6 point 2.

`writeNow`, `appendNow`, `Fs.copyNow`, `NativeGit.commitNow` and the other
irreversible names are still refused in `>`.

**Journalled operations.** Inside a `>!` statement that is a stage, each
irreversible operation is written to the stage journal: "started" before
it runs, and its outcome after. `--resume` runs an unfinished stage again,
and then:

- an operation that finished answers its recorded outcome and does not
  run (`[sol --resume] stage "release": not repeated: ...`);
- one that failed runs again. Failed means it answered `Err`, a process
  left with a code other than 0, or it panicked;
- one that started and did not finish stops the resume, names the
  operation and its key, and says to run with `--resume --redo 'KEY'` or
  without `--resume`;
- if the stage asks for an operation the journal does not expect next,
  the resume stops: the stage did not replay the same way.

The key is the operation, a hash of its arguments, and how many times
that pair has occurred in the stage, for example
`Proc.runNow#57f94e4fe4d9#1`. `Stage.once "label" (fn _ -> ...)` journals
the result of the whole function under `once:label#1`, and the operations
inside it are not journalled one by one. Outside a `>!` stage it just
calls the function.

Journalled by name: `Proc.runNow`, `Proc.streamNow`, `Proc.inheritNow`,
`Proc.pipeline`, `Http.request`, `Http.download`, `Fs.copyNow`,
`Fs.copyPublishNow`, `Fs.renameNow`, `NativeGit.push`, their token forms,
and `writeNow`, `appendNow`, `shNow`. An operation whose arguments are not
plain data (or a capability) is not journalled and runs again on resume.
One whose result cannot be kept is journalled as run-again.

Tests: group 49 of [tests/EffectsCheck.hs](../tests/EffectsCheck.hs).

**Different from §12:**

- **Undo comes from primitives, not from the declared inverse.**
  `| compensable (undo)` on an effect operation is still checked by the
  handler rule (§12.2), and the report shows it. The runtime does not
  perform `undo` by itself when a statement aborts. What it undoes is the
  compensable primitives the handler reached. A handler of a compensable
  operation is therefore written with those primitives.
- **No general pivot rule.** §12.6 point 1 refused an irreversible
  operation after a compensable one. The undo log is kept only in `>`
  statements, and `>` cannot reach an irreversible primitive, so the case
  does not arise. In a `>!` statement the four primitives are ordinary
  immediate operations and nothing is undone.
- **The undo log is in memory.** It is not in the saga journal. A crash or
  a kill between a compensable operation and the end of its statement
  leaves the operation done. The Git saga keeps its own durable journal as
  before.
- **`Proc.runUndoable` trusts the author.** Nothing checks that `undoSpec`
  takes back what `spec` did. It has no `unsafe` gate. See the open point
  below.
- **A failed operation runs again on resume.** §12.6 point 5 returned
  every done outcome. Replaying a failure would stop the resumed stage at
  the same place for ever, and trying the failed step again is what a
  resume is for.
- **No `--done KEY`.** Only `--redo KEY`. A value for the missing outcome
  would have to be typed on the command line. The user who knows the
  operation happened can start over without `--resume`, or wrap the step
  in a check of their own.
- **No token forms for the new primitives.** `--sandbox` refuses them.

**Not built:**

- Deferred work (`Defer.run`) is still not journalled. §14 said stage 3
  would close the gap between a commit and its deferred work; it does not.
  The journal here covers `>!` stages only.
- Operations reached through `Stream.*` handles are not journalled.

**Open for the owner:** whether `Proc.runUndoable` should need `unsafe`,
or a grant, since its inverse is asserted and not checked.

### 15.1 Decided: `Proc.runUndoable` needs `unsafe` (4 December)

The owner settled the open point above. `Proc.runUndoable` is compensable
on the author's word, which is the case §7 point 2 names: a class stronger
than the code proves. Its use is now refused unless it sits in a function
whose signature is marked `unsafe`, or in a file that starts
`unsafe program.`:

```
undoableTouch : unsafe String -> Result ProcessResult String | effect IO .
undoableTouch path = Proc.runUndoable (P.spec ["touch", path]) (P.spec ["rm", path]).
```

A statement that calls it directly gets the same message, and is told to
move the call into a marked function or to mark the file. A statement may
call a marked function, as `main` may. The safe/unsafe check no longer
calls such a marker redundant. The other four compensable primitives have
exact inverses kept by the runtime and need no marker.
