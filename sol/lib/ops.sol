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

coeffect Workspace : String.

ConflictInfo = { path : String, identical : Bool, generated : Bool }.
ConflictDecision = Type (Replace | KeepExisting | Rename String | Skip).

ProcessFailureInfo = { attempt : Int, code : Int, stderr : String, spec : ProcessSpec String }.
ProcessDecision = Type (Retry | RetryWith (ProcessSpec String) | Abandon).

effect FileRead {
  readText : String -> Result String String,
  exists : String -> Bool
}.

effect FileWrite {
  writeText : String -> String -> Result Unit String,
  remove : String -> Result Unit String
}.

effect Process {
  run : ProcessSpec String -> Result ProcessResult String
}.

effect Warning {
  report : String -> Unit
}.

effect FileConflict {
  resolve : ConflictInfo -> ConflictDecision
}.

effect ProcessFailure {
  resolve : ProcessFailureInfo -> ProcessDecision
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
