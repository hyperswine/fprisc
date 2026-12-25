# The same After -> Begin, Every -> three Pulses, Quit test on each driver.
# Each program compares the transition sequence to Mvu.play before opening.
# The Live one runs twice, compiled and by Sol on its own server, from one source.
H = use "helpers".
runIn dir argv =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec argv dir [] "" 15000));
  if code == 0 then out else error "{argv}: {out}{err}".
check ok why = if ok then Unit else error why.
build root work name =
  ProcessResult code out err = H.call ["{root}/fpr","build","{root}/tests/mvu/{name}.fpr","-o","{work}/{name}"] [("FPR_HOME",root)] 420000;
  check (code == 0) "{name}: {out}{err}".
terminal work =
  capture = "{work}/screen";
  argv = if String.trim (runIn work ["uname"]) == "Darwin" then ["script","-q",capture,"{work}/terminal"]
         else ["script","-q","-e","-c","{work}/terminal",capture];
  # Leave the input pipe open until the application quits of its own accord.
  proc = unwrap (Child.open argv);
  (last,child) = Child.expect "count 4" 10000 proc;
  status = unwrap (Child.wait 5000 child);
  _ = unwrap last;
  screen = readPath capture;
  _ = check (status == 0) "terminal exit {status}";
  List.map (fn n -> check (String.contains "count {n}" screen) "missing count {n}") [0,1,2,3,4].
# the Live program keeps its journal in its own folder
served root work name argv =
  dir = "{work}/{name}"; _ = runIn work ["mkdir",dir];
  live = runIn dir argv;
  _ = check (String.contains "stopped" live) "Live, {name}: {live}";
  events = String.lines (String.trim (readPath "{dir}/live.kvlog"));
  labels = List.map (fn row -> if String.contains "\"Begin\"" row then 1 else if String.contains "\"Pulse\"" row then 2 else 0) events;
  check (labels == [1,2,2,2]) "Live, {name}: unexpected timer journal {events}".
>! root = H.root Unit;
  work = tempDir "fpr-mvu";
  _ = List.map (build root work) ["terminal","game","live"];
  _ = terminal work;
  game = runIn work ["{work}/game"];
  _ = check (String.contains "game over [mvu:" game and String.contains "1 statics builds" game) game;
  _ = served root work "compiled" ["{work}/live"];
  _ = served root work "Sol" ["{root}/fpr","sol","{root}/tests/mvu/live.fpr"];
  print "MVU counter: play, terminal, game, and Live compiled and in Sol, passed".
