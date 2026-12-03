# Mutation classes: typed control of how Sol scripts change the world (amendment)

4 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md) (§16.6,
"External operations") and to
[each statement is a transaction](2026-11-26-SOL-PROGRESSIVE-COMMITS.md).
Nothing here is decided and nothing changes code. It uses the declaration
syntax of the [syntax amendment](2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
(PR #145) and the capability tokens of the
[capabilities amendment](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md)
(PR #144).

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
