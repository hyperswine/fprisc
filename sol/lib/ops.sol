# sol/lib/ops.sol -- Structured operational effects, coeffects, managed
# workspaces, and recoverable policy helpers for Sol scripts
# (docs/2026-12-02-EFFECTS-PROPOSAL.md, Milestone 4).
#
#   Ops = use "sol/lib/ops".
#
# Coeffects:
#   Ops.Workspace : String         -- managed workspace root directory
#
# Effects:
#   Ops.FileRead       -- readText, exists
#   Ops.FileWrite      -- writeText, remove
#   Ops.Process        -- run (ProcessSpec String -> Result ProcessResult String)
#   Ops.Warning        -- report (String -> Unit)
#   Ops.FileConflict   -- resolve (ConflictInfo -> ConflictDecision)
#   Ops.ProcessFailure -- resolve (ProcessFailureInfo -> ProcessDecision)

profile sol, effects.
Workspace = Coeffect String.

ConflictInfo = Record { path : String, identical : Bool, generated : Bool }.
ConflictDecision = Type (Replace | KeepExisting | Rename String | Skip).

ProcessFailureInfo = Record { attempt : Int, code : Int, stderr : String, spec : ProcessSpec String }.
ProcessDecision = Type (Retry | RetryWith (ProcessSpec String) | Abandon).

# Each operation declares its mutation class
# (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, section 12): what a handler
# of it may do. File operations go through the statement's transaction, so a
# statement that performs them stays retryable. A process runs now and is
# not undone. The two `resolve` operations decide; they may ask, not act.
FileRead = Effect {
  readText : String -> Result String String | txn,
  exists : String -> Bool | txn
}.

FileWrite = Effect {
  writeText : String -> String -> Result Unit String | txn,
  remove : String -> Result Unit String | txn
}.

Process = Effect {
  run : ProcessSpec String -> Result ProcessResult String | irreversible
}.

Warning = Effect {
  report : String -> Unit
}.

FileConflict = Effect {
  resolve : ConflictInfo -> ConflictDecision | observe
}.

ProcessFailure = Effect {
  resolve : ProcessFailureInfo -> ProcessDecision | observe
}.

# Recursively remove a directory tree within the active transaction.
removeTree : String -> Result Unit String.
removeTree dir =
  case Try.walk dir 64 100000 False of
    Err (FsError _ _ FsMissing _) -> Ok Unit
  | Err e -> Err (str e)
  | Ok entries ->
      ( _ = List.fold (fn _ entry -> case entry of WalkEntry p KDir _ -> rmdir p | WalkEntry p _ _ -> rm p) Unit (List.rev entries);
        rmdir dir;
        Ok Unit ).

# Managed temporary workspace provider for `with managed (Ops.tempWorkspace "build") as Ops.Workspace in { ... }`.
# Cleans up non-empty workspaces recursively on scope exit.
tempWorkspace : String -> { acquire : Unit -> Result String String, release : String -> Result Unit String }.
tempWorkspace prefix =
  { acquire = fn _ -> mapErr (fn e -> str e) (Try.tempDir prefix),
    release = fn dir -> removeTree dir }.

# Resolve a path relative to the active Workspace coeffect.
workspacePath : String -> String | coeffect Workspace.
workspacePath rel = "{get Workspace}/{rel}".

# Write text to `path`, consulting `FileConflict.resolve` if `path` already exists.
writeChecked : String -> String -> Bool -> Result Unit String
  | effect FileRead, FileWrite, FileConflict.
writeChecked path content generated =
  if perform FileRead.exists path then
    ( existing = perform FileRead.readText path;
      same = case existing of Ok s -> s == content | Err _ -> False;
      decision = perform FileConflict.resolve { path = path, identical = same, generated = generated };
      case decision of
        Replace -> perform FileWrite.writeText path content
      | KeepExisting -> Ok Unit
      | Rename nextPath -> perform FileWrite.writeText nextPath content
      | Skip -> Ok Unit )
  else
    perform FileWrite.writeText path content.

# Run a structured process with bounded policy-driven retry via `ProcessFailure`.
# Requires maxAttempts >= 1 and is provably terminating via `remaining` fuel descent.
# For multi-stage workflows, pair `stage "Name" { ... }` with per-statement `>` commits
# so each completed stage publishes independently while a later stage failure rolls back only itself.
runWithRetry : (maxAttempts : Int | maxAttempts >= 1) -> ProcessSpec String -> Result ProcessResult String
  | effect Process, ProcessFailure.
runWithRetry maxAttempts spec = runAttempt 1 maxAttempts spec.

runAttempt : Int -> (remaining : Int | remaining >= 1 and measure remaining) -> ProcessSpec String -> Result ProcessResult String
  | effect Process, ProcessFailure.
runAttempt attempt remaining spec =
  case perform Process.run spec of
    Ok (ProcessResult 0 out err) -> Ok (ProcessResult 0 out err)
  | Ok (ProcessResult code out err) ->
      if remaining <= 1 then Err "process exited {code}: {err}{out}"
      else
        ( decision = perform ProcessFailure.resolve { attempt = attempt, code = code, stderr = err, spec = spec };
          case decision of
            Retry -> runAttempt (attempt + 1) (remaining - 1) spec
          | RetryWith nextSpec -> runAttempt (attempt + 1) (remaining - 1) nextSpec
          | Abandon -> Err "abandoned after attempt {attempt} (exit {code}): {err}" )
  | Err msg ->
      if remaining <= 1 then Err msg
      else
        ( decision = perform ProcessFailure.resolve { attempt = attempt, code = -1, stderr = msg, spec = spec };
          case decision of
            Retry -> runAttempt (attempt + 1) (remaining - 1) spec
          | RetryWith nextSpec -> runAttempt (attempt + 1) (remaining - 1) nextSpec
          | Abandon -> Err "abandoned after attempt {attempt}: {msg}" ).

# ---- Dry-run, test fixture, and standard handler helpers (Milestone 6) ------

# Pure no-op managed workspace provider for dry-run and unit tests.
# Never creates or deletes directories on the host filesystem.
dryRunWorkspace : String -> { acquire : Unit -> Result String String, release : String -> Result Unit String } | pure.
dryRunWorkspace root =
  { acquire = fn _ -> Ok root,
    release = fn _ -> Ok Unit }.

# In-memory fixture lookup for `Ops.FileRead.readText` in dry-run / test handlers.
fixtureRead : (files : List (String, String) | measure files) -> String -> Result String String | pure.
fixtureRead files path =
  case files of
    Nil -> Err "missing fixture file: {path}"
  | (p, body) :: rest -> if p == path then Ok body else fixtureRead rest path.

# In-memory fixture membership check for `Ops.FileRead.exists`.
fixtureExists : (files : List (String, String) | measure files) -> String -> Bool | pure.
fixtureExists files path =
  case files of
    Nil -> False
  | (p, _) :: rest -> if p == path then True else fixtureExists rest path.

# No-op `Ops.FileWrite` handlers for dry-run / test runs (never touch host disk).
dryRunWrite : String -> String -> Result Unit String | pure.
dryRunWrite _ _ = Ok Unit.

dryRunRemove : String -> Result Unit String | pure.
dryRunRemove _ = Ok Unit.

# Standard transactional `Ops.FileRead` / `Ops.FileWrite` handlers for live Sol runs.
transactionalRead : String -> Result String String.
transactionalRead path = mapErr (fn e -> str e) (Try.readPath path).

transactionalWrite : String -> String -> Result Unit String.
transactionalWrite path content = (writePath path content; Ok Unit).

transactionalRemove : String -> Result Unit String.
transactionalRemove path = (rm path; Ok Unit).

# Default conflict policy: keep identical files, replace generated artifacts, skip hand-edited files.
defaultConflictPolicy : ConflictInfo -> ConflictDecision | pure.
defaultConflictPolicy info =
  if info.identical then KeepExisting
  else if info.generated then Replace
  else Skip.

# Fixture-backed `Ops.Process.run` handler matching the executable (head of `argv`).
mockProcessFrom : (table : List (String, ProcessResult) | measure table) -> ProcessSpec String -> Result ProcessResult String | pure.
mockProcessFrom table spec =
  case spec of
    ProcessSpec argv _ _ _ _ ->
      case argv of
        Nil -> Err "mock process: empty argv"
      | cmd :: _ -> lookupMockProc table cmd.

lookupMockProc : (table : List (String, ProcessResult) | measure table) -> String -> Result ProcessResult String | pure.
lookupMockProc table cmd =
  case table of
    Nil -> Err "mock process: unexpected command '{cmd}'"
  | (name, res) :: rest -> if name == cmd then Ok res else lookupMockProc rest cmd.

# Bounded retry policy for `Ops.ProcessFailure.resolve`.
retryUpTo : Int -> ProcessFailureInfo -> ProcessDecision | pure.
retryUpTo maxAttempts info =
  if info.attempt < maxAttempts then Retry else Abandon.

# Silent handler for `Ops.Warning.report`.
ignoreWarning : String -> Unit | pure.
ignoreWarning _ = Unit.

# Console handler for `Ops.Warning.report`.
logWarning : String -> Unit.
logWarning msg = print "[warn] {msg}".

# ---- Live process & immediate workspace helpers for real Sol scripts --------

# Live `Ops.Process.run` handler capturing stdout/stderr via `Proc.runNow`.
liveProcess : ProcessSpec String -> Result ProcessResult String.
liveProcess spec = mapErr (fn e -> str e) (Proc.runNow spec).

# Live `Ops.Process.run` handler streaming stdout/stderr via `Proc.streamNow`.
streamProcess : ProcessSpec String -> Result ProcessResult String.
streamProcess spec =
  case Proc.streamNow spec of
    Ok code -> Ok (ProcessResult code "" "")
  | Err e -> Err (str e).

# A failing command stays a Result so callers can clean up before aborting.
tryCommand : ProcessSpec String -> Result Unit String | effect Process.
tryCommand spec =
  ProcessSpec argv _ _ _ _ = spec;
  if argv == [] then Err "expected a command" else
  perform Process.run spec |>? (fn result -> case result of
      ProcessResult 0 _ _ -> Ok Unit
    | ProcessResult code _ err -> Err "{argv ! 0} exited {code}: {err}").

# Perform `Ops.Process.run` for an argv command with optional env; error on non-zero exit.
runCommandEnv : List (String, String) -> List String -> Unit | effect Process.
runCommandEnv env argv =
  case perform Process.run (ProcessSpec argv "" env "" 0) of
    Ok (ProcessResult 0 _ _) -> Unit
  | Ok (ProcessResult code _ err) -> error "exit {code}: {argv} {err}"
  | Err msg -> error "{argv}: {msg}".

# Perform `Ops.Process.run` for an argv command; error on non-zero exit.
runCommand : List String -> Unit | effect Process.
runCommand argv = runCommandEnv [] argv.

# Perform `Ops.Process.run` and return trimmed stdout; error on non-zero exit.
queryCommand : List String -> String | effect Process.
queryCommand argv =
  case perform Process.run (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 out _) -> String.trim out
  | Ok (ProcessResult code _ err) -> error "exit {code}: {argv}: {err}"
  | Err msg -> error "{argv}: {msg}".

# Perform `Ops.Process.run` to test a filesystem predicate (`test <flag> <path>`).
testPath : String -> String -> Bool | effect Process.
testPath flag path =
  case perform Process.run (ProcessSpec ["test", flag, path] "" [] "" 0) of
    Ok (ProcessResult 0 _ _) -> True
  | _ -> False.

# Managed immediate temporary directory under `parent` (for `>!` scripts).
# Acquires via `mktemp -d` and releases via `rm -rf` on scope exit.
tempDirIn : String -> String -> { acquire : Unit -> Result String String, release : String -> Result Unit String }.
tempDirIn parent prefix =
  { acquire = fn _ ->
      case Proc.runNow (ProcessSpec ["mktemp", "-d", "{parent}/{prefix}-XXXXXXXX"] "" [] "" 0) of
        Ok (ProcessResult 0 out _) -> Ok (String.trim out)
      | Ok (ProcessResult code _ err) -> Err "mktemp exited {code}: {err}"
      | Err e -> Err (str e),
    release = fn dir ->
      case Proc.runNow (ProcessSpec ["rm", "-rf", dir] "" [] "" 0) of
        Ok (ProcessResult 0 _ _) -> Ok Unit
      | Ok (ProcessResult code _ err) -> Err "rm -rf {dir} exited {code}: {err}"
      | Err e -> Err (str e) }.
