# Intent: exercise the same operations through real, planned and fixture
# handlers. A process fixture must never succeed on argv[0] alone.
profile sol, effects.
O = use "sol/lib/ops".
H = use "helpers".
must label ok = if ok then Unit else error "ops: {label}".
cmd args = ProcessSpec args "" [] "" 5000.
cat path = cmd ["cat",path].

cycleFile : String -> Unit -> String | effect O.FileWriteNow, O.Process.
cycleFile path u =
  unwrap (perform O.FileWriteNow.writeText path "canary");
  ProcessResult code body err = unwrap (perform O.Process.run (cat path));
  unwrap (perform O.FileWriteNow.remove path);
  body.

plan : String -> Unit -> String | effect O.FileWriteNow, O.Process, O.ProcessQuery.
plan path u =
  unwrap (perform O.FileWriteNow.writeText path "secret");
  O.runCommand ["touch",path];
  must "negative test" (unwrap (O.pathMatches "-f" path) == False);
  unwrap (O.askCommand ["printf","answer"]).

settings : Unit -> Unit | effect O.Env, O.Clock, O.FileRead, O.Warning.
settings u =
  must "fixture" (unwrap (perform O.FileRead.readText "virtual") == "ok");
  must "exists" (perform O.FileRead.exists "virtual");
  must "flag" (unwrap (perform O.Env.flag False "FLAG"));
  must "missing default" (unwrap (perform O.Env.flag True "unset"));
  must "missing" (unwrap (perform O.Env.get "unset") == EnvMissing);
  must "clock" (perform O.Clock.monotonicMs Unit == 123);
  perform O.Warning.report "private".

pair : Unit -> (String, String) | effect O.ProcessQuery, O.Process.
pair u =
  first = unwrap (O.askCommand ["printf","answer"]);
  ProcessResult _ second _ = unwrap (perform O.Process.run (cmd ["printf","private"]));
  (first,second).
keep op spec result = result.

>! dir = tempDir "sol-ops"; path = "{dir}/file";
  must "dry query" (O.dryRun (plan path) == "answer");
  must "dry write" (exists path == False);
  must "live cat" (O.liveNow (cycleFile "{dir}/live") == "canary");
  must "live remove" (exists "{dir}/live" == False);
  must "logging" (O.logging (cycleFile "{dir}/logged") == "canary");
  O.mock [] [("virtual","ok")] [("FLAG","YeS")] 123 settings;
  tape = [O.expectRun (cat path) (Ok (ProcessResult 0 "mock body" ""))];
  must "mock" (O.mock tape [] [] 0 (cycleFile path) == "mock body");
  must "no mock write" (exists path == False);
  (real,redacted) = O.record pair;
  must "live record" (real == ("answer","private"));
  must "redacted" (O.replay redacted pair == ("",""));
  (actual,full) = O.recordWith keep pair;
  must "replay" (O.replay full pair == actual);
  must "nested" (O.withSettings (fn _ -> O.withProcesses pair) == actual);
  must "live subset" (O.withProcesses pair == actual);
  must "default" (unwrap (Env.switch True "SOL_OPS_MISSING_47CA"));
  must "empty" (unwrap (Env.parseSwitch True "flag" ""));
  must "off" (unwrap (Env.parseSwitch True "flag" "oFF") == False);
  must "reject" (case Env.parseSwitch True "flag" "bad" of Err msg -> String.contains "flag" msg | _ -> False);
  rmdir dir.

# Compile invalid handlers and run invalid tapes in isolated child scripts.
reject root path flags body expected =
  writeNow path "profile sol, effects.\nO = use \"sol/lib/ops\".\n{body}\n";
  ProcessResult code out err = H.call (List.append ["{root}/fpr","sol"] (List.append flags [path])) [("FPR_HOME",root)] 15000;
  must "expected {expected}, got {code} {out}{err}" (code != 0 and String.contains expected "{out}{err}").
>! root = H.root Unit; dir = tempDir "ops-reject"; path = "{dir}/bad.sol";
  reject root path ["--check"] ">! print (handle O.ProcessQuery.query s -> O.liveProcess s in {String.fromCode 123} O.askCommand [\"true\"] {String.fromCode 125})." "declared observe";
  reject root path ["--check"] ">! print (handle O.FileWrite.writeText p s -> O.immediateWrite p s | O.FileWrite.remove p -> Ok Unit in {String.fromCode 123} perform O.FileWrite.remove \"x\" {String.fromCode 125})." "declared txn";
  reject root path ["--check"] "> print (Fs.removeNow \"unused\")." "Fs.removeNow";
  reject root path ["--check"] "> O.liveNow (fn _ -> O.runCommand [\"true\"])." "immediate operation";
  reject root path ["--sandbox"] "> print (O.live (fn _ -> O.askCommand [\"true\"]))." "Proc.queryWith";
  reject root path ["--sandbox"] ">! print (Fs.removeNow \"{dir}/never-created\")." "Fs.removeWith";
  writeNow path "> c = unwrap (Cap.proc (Cap.root Unit) \"printf\"); print (Proc.queryWith c (ProcessSpec [\"printf\",\"ok\"] \"\" [] \"\" 0)).";
  ProcessResult granted out _ = H.call ["{root}/fpr","sol","--sandbox","--allow","proc=printf",path] [] 10000;
  must "allowed query" (granted == 0 and String.contains "ProcessResult 0 ok" out);
  writeNow "{dir}/target" "disposable";
  writeNow path ">! c = unwrap (Cap.fs (Cap.root Unit) \"{dir}\"); print (Fs.removeWith c \"{dir}/target\").";
  ProcessResult removed output _ = H.call ["{root}/fpr","sol","--sandbox","--allow","fs={dir}",path] [] 10000;
  must "allowed remove" (removed == 0 and String.contains "Ok" output and not (exists "{dir}/target"));
  # f intentionally shadows a formal in the transitive helper graph.
  header = "s = ProcessSpec [\"make\",\"check\"] \"\" [] \"\" 0.\ne = O.expectRun s (Ok (ProcessResult 0 \"\" \"\")).\nf : Unit -> Unit | effect O.Process.\nf _ = O.runCommand [\"make\",\"test\"].\n";
  reject root path [] "{header}>! O.replay [e] f." "wrong run request";
  reject root path [] "{header}>! O.replay [] f." "unexpected run";
  reject root path [] "{header}>! O.replay [e] (fn _ -> Unit)." "unused process events";
  reject root path [] ">! h = Plan.openTrace Unit; print (Plan.finishTrace h); print (Plan.finishTrace h)." "closed or expired";
  reject root path [] "token = > Plan.openTrace Unit.\n> print (Plan.finishTrace token)." "closed or expired";
  unwrap (O.immediateRemove path);
  rmdir dir.

# Transactional files become visible after commit, across statements.
folder = > tempDir "ops-txn".
> O.live (fn _ -> unwrap (perform O.FileWrite.writeText "{folder}/file" "queued")).
> must "committed" (O.live (fn _ -> unwrap (perform O.FileRead.readText "{folder}/file")) == "queued").
> O.live (fn _ -> unwrap (perform O.FileWrite.remove "{folder}/file")).
> must "removed" (not (exists "{folder}/file")); rmdir folder.

# No argument boundary, option or operation may disappear from a trace key.
> key = O.requestKey "run" (ProcessSpec ["make","a","bc"] "" [] "" 0);
  changed spec = must "key collision" (key != O.requestKey "run" spec);
  changed (ProcessSpec ["make","ab","c"] "" [] "" 0);
  changed (ProcessSpec ["make","a","bc"] "." [] "" 0);
  changed (ProcessSpec ["make","a","bc"] "" [("FLAG","1")] "" 0);
  changed (ProcessSpec ["make","a","bc"] "" [] "input" 0);
  changed (ProcessSpec ["make","a","bc"] "" [] "" 1);
  must "query key" (key != O.requestKey "query" (ProcessSpec ["make","a","bc"] "" [] "" 0));
  must "observed" (O.withSettings (fn _ -> perform O.Clock.monotonicMs Unit) >= 0);
  must "live get" (O.live (fn _ -> perform O.Env.get "FPR_HOME") == Env.get "FPR_HOME").


# Repeating one request consumes successive answers, including errors.
>! s = cmd ["unavailable-tool"];
  first = O.expectRun s (Err "missing");
  second = O.expectRun s (Ok (ProcessResult 7 "out" "err"));
  results = O.replay [first,second] (fn _ ->
    a = perform O.Process.run s;
    b = perform O.Process.run s;
    (a,b));
  must "ordered answers" (results == (Err "missing", Ok (ProcessResult 7 "out" "err")));
  print "ops-handlers: PASS".
