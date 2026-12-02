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
