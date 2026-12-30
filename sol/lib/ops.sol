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
#   Ops.FileWrite      -- writeText, remove at commit
#   Ops.FileWriteNow   -- writeText, remove immediately
#   Ops.ProcessQuery   -- query (trusted observations run even in dryRun)
#   Ops.Env            -- get, flag
#   Ops.Clock          -- monotonicMs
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

# Intent: add operations without invalidating existing exhaustive handlers.
# Query is a caller's promise about the command. It really runs in dryRun.
ProcessQuery = Effect {
  query : ProcessSpec String -> Result ProcessResult String | observe
}.
FileWriteNow = Effect {
  writeText : String -> String -> Result Unit String | irreversible,
  remove : String -> Result Unit String | irreversible
}.
Env = Effect {
  get : String -> Result EnvValue String | observe,
  flag : Bool -> String -> Result Bool String | observe
}.
Clock = Effect { monotonicMs : Unit -> Int | observe }.

askCommand : List String -> Result String String | effect ProcessQuery.
askCommand argv =
  perform ProcessQuery.query (ProcessSpec argv "" [] "" 0) |>? (fn r ->
    case r of
      ProcessResult 0 out _ -> Ok (String.trim out)
    | ProcessResult code _ _ -> Err "query exited {code}").

pathMatches : String -> String -> Result Bool String | effect ProcessQuery.
pathMatches flag path =
  perform ProcessQuery.query (ProcessSpec ["test", flag, path] "" [] "" 0) |>? (fn r ->
    case r of
      ProcessResult 0 _ _ -> Ok True
    | ProcessResult 1 _ _ -> Ok False
    | ProcessResult code _ _ -> Err "test exited {code}").

immediateWrite path body = (writeNow path body; Ok Unit).
immediateRemove path = mapErr (fn e -> str e) (Fs.removeNow path).

# Narrow adapters allow a custom policy for the rest of a script.
# Standard live handlers use token-free primitives. In --sandbox install
# your own handlers with Proc.queryWith, Proc.runWith or Fs.removeWith.
withProcesses : (Unit -> a | effect Process, ProcessQuery) -> a | effect IO.
withProcesses k = handle
    Process.run spec -> liveProcess spec
  | ProcessQuery.query spec -> Proc.query spec
  in { k Unit }.

withSettings : (Unit -> a | effect Env, Clock) -> a | effect IO.
withSettings k = handle
    Env.get key -> Env.get key
  | Env.flag def key -> Env.switch def key
  | Clock.monotonicMs u -> Sys.uptimeMs u
  in { k Unit }.

# Transactional statements may queue writes. Immediate scripts must use
# FileWriteNow so that subsequent child processes see the new contents.
live : (Unit -> a | effect FileRead, FileWrite, Warning, Env, Clock, ProcessQuery) -> a | effect IO.
live k = handle
    FileRead.readText path -> transactionalRead path
  | FileRead.exists path -> exists path
  | FileWrite.writeText path body -> transactionalWrite path body
  | FileWrite.remove path -> transactionalRemove path
  | Warning.report message -> logWarning message
  | Env.get key -> Env.get key
  | Env.flag def key -> Env.switch def key
  | Clock.monotonicMs u -> Sys.uptimeMs u
  | ProcessQuery.query spec -> Proc.query spec
  in { k Unit }.

liveNow : (Unit -> a | effect Process, ProcessQuery, FileRead, FileWriteNow, Warning, Env, Clock) -> a | effect IO.
liveNow k = handle
    Process.run spec -> liveProcess spec
  | ProcessQuery.query spec -> Proc.query spec
  | FileRead.readText path -> transactionalRead path
  | FileRead.exists path -> exists path
  | FileWriteNow.writeText path body -> immediateWrite path body
  | FileWriteNow.remove path -> immediateRemove path
  | Warning.report message -> logWarning message
  | Env.get key -> Env.get key
  | Env.flag def key -> Env.switch def key
  | Clock.monotonicMs u -> Sys.uptimeMs u
  in { k Unit }.

# Only operation labels are printed. argv, paths, bodies and even warning
# messages can carry secrets. A dry run has no simulated filesystem.
dryRun : (Unit -> a | effect Process, ProcessQuery, FileRead, FileWrite, FileWriteNow, Warning, Env, Clock) -> a | effect IO.
dryRun k = handle
    Process.run spec -> (print "PLAN Process.run"; Ok (ProcessResult 0 "" ""))
  | ProcessQuery.query spec -> Proc.query spec
  | FileRead.readText path -> transactionalRead path
  | FileRead.exists path -> exists path
  | FileWrite.writeText path body -> (print "PLAN FileWrite.writeText"; Ok Unit)
  | FileWrite.remove path -> (print "PLAN FileWrite.remove"; Ok Unit)
  | FileWriteNow.writeText path body -> (print "PLAN FileWriteNow.writeText"; Ok Unit)
  | FileWriteNow.remove path -> (print "PLAN FileWriteNow.remove"; Ok Unit)
  | Warning.report message -> print "PLAN Warning.report"
  | Env.get key -> Env.get key
  | Env.flag def key -> Env.switch def key
  | Clock.monotonicMs u -> Sys.uptimeMs u
  in { k Unit }.

# Logging has the same mutation surface as liveNow.
logging : (Unit -> a | effect Process, ProcessQuery, FileRead, FileWriteNow, Warning, Env, Clock) -> a | effect IO.
logging k =
  h = Plan.openTrace Unit;
  value = handle
      Process.run spec -> (logLabel h "LIVE Process.run"; liveProcess spec)
    | ProcessQuery.query spec -> (logLabel h "LIVE ProcessQuery.query"; Proc.query spec)
    | FileRead.readText path -> (logLabel h "LIVE FileRead.readText"; transactionalRead path)
    | FileRead.exists path -> (logLabel h "LIVE FileRead.exists"; exists path)
    | FileWriteNow.writeText path body -> (logLabel h "LIVE FileWriteNow.writeText"; immediateWrite path body)
    | FileWriteNow.remove path -> (logLabel h "LIVE FileWriteNow.remove"; immediateRemove path)
    | Warning.report message -> logLabel h "LIVE Warning.report"
    | Env.get key -> (logLabel h "LIVE Env.get"; Env.get key)
    | Env.flag def key -> (logLabel h "LIVE Env.flag"; Env.switch def key)
    | Clock.monotonicMs u -> (logLabel h "LIVE Clock.monotonicMs"; Sys.uptimeMs u)
    in { k Unit };
  List.fold (fn _ entry -> case entry of (label,_) -> print label) Unit (Plan.finishTrace h);
  value.

# Flush labels only after the last immediate action. Printing within a
# query would violate observe and could queue work before the next tool.
logLabel h label = (index = Plan.noteTrace h (label, Err ""); Unit).

# A framed request preserves empty fields, separators and environment order.
# Fingerprints avoid plaintext in traces but are guessable for small inputs.
frame text = "{String.len text}:{text}".
framed items = frame (String.join "" (List.map frame items)).
requestKey op spec =
  ProcessSpec argv cwd env input timeout = spec;
  pairs = List.map (fn pair -> case pair of (k,v) -> String.join "" [frame k, frame v]) env;
  raw = String.join "" [frame op, framed argv, frame cwd, framed pairs, frame input, frame (str timeout)];
  Hex.encode (Sha256.bytes (unwrap (Utf8.encode raw))).

expectRun spec answer = (requestKey "run" spec, answer).
expectQuery spec answer = (requestKey "query" spec, answer).

# The live caller receives the real result. Only the selected projection
# survives in the trace. Use recordWith for explicitly reviewed fixture data.
statusOnly op spec answer = case answer of
    Ok (ProcessResult code _ _) -> Ok (ProcessResult code "" "")
  | Err _ -> Err "redacted process error".

capture h project op spec answer =
  index = Plan.noteTrace h (requestKey op spec, project op spec answer);
  answer.

recordWith : (String -> ProcessSpec String -> Result ProcessResult String -> Result ProcessResult String | pure) -> (Unit -> a | effect Process, ProcessQuery) -> (a, List (String, Result ProcessResult String)) | effect IO.
recordWith project k =
  h = Plan.openTrace Unit;
  value = handle
      Process.run spec -> capture h project "run" spec (liveProcess spec)
    | ProcessQuery.query spec -> capture h project "query" spec (Proc.query spec)
    in { k Unit };
  (value, Plan.finishTrace h).

record : (Unit -> a | effect Process, ProcessQuery) -> (a, List (String, Result ProcessResult String)) | effect IO.
record k = recordWith statusOnly k.

# A mismatch is a broken test even when the callback discards its Result.
nextReply h tape op spec =
  i = Plan.noteTrace h ("", Err "");
  if i >= List.len tape then error "unexpected {op} at event {i}" else
    ( (key, answer) = tape ! i;
      if key == requestKey op spec then answer else error "wrong {op} request at event {i}" ).

finishReplay h tape value =
  used = List.len (Plan.finishTrace h);
  if used == List.len tape then value else error "unused process events after {used}".

replay : List (String, Result ProcessResult String) -> (Unit -> a | effect Process, ProcessQuery) -> a | effect IO.
replay tape k =
  h = Plan.openTrace Unit;
  value = handle
      Process.run spec -> nextReply h tape "run" spec
    | ProcessQuery.query spec -> nextReply h tape "query" spec
    in { k Unit };
  finishReplay h tape value.

fixtureEnv pairs key = case fixtureRead pairs key of
    Ok text -> Ok (EnvText text)
  | Err _ -> Ok EnvMissing.
fixtureFlag pairs def key = case fixtureRead pairs key of
    Ok text -> Env.parseSwitch def key text
  | Err _ -> Ok def.

# A read-only snapshot. Writes are acknowledged and discarded. Only
# operations performed via these effects are intercepted.
mock : List (String, Result ProcessResult String) -> List (String, String) -> List (String, String) -> Int -> (Unit -> a | effect Process, ProcessQuery, FileRead, FileWrite, FileWriteNow, Warning, Env, Clock) -> a | effect IO.
mock tape files env tick k =
  h = Plan.openTrace Unit;
  value = handle
      Process.run spec -> nextReply h tape "run" spec
    | ProcessQuery.query spec -> nextReply h tape "query" spec
    | FileRead.readText path -> fixtureRead files path
    | FileRead.exists path -> fixtureExists files path
    | FileWrite.writeText path body -> dryRunWrite path body
    | FileWrite.remove path -> dryRunRemove path
    | FileWriteNow.writeText path body -> dryRunWrite path body
    | FileWriteNow.remove path -> dryRunRemove path
    | Warning.report message -> ignoreWarning message
    | Env.get key -> fixtureEnv env key
    | Env.flag def key -> fixtureFlag env def key
    | Clock.monotonicMs u -> tick
    in { k Unit };
  checked = finishReplay h tape value;
  print "MOCKED: asked for {List.len tape} commands";
  checked.
