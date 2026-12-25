# Intent: publications and the reload gate on a real host, with no browser and
# no Node: what live-reload.sol cannot reach where Node is missing (CI).  Each
# part failed before 26 December 2026 (docs/2026-12-26-WATCH-UNDER-AN-EDITOR.md).
#   1. A running program goes back to a version it has already loaded, as an
#      undo in the editor asks it to (tests/livereload_back.fpr,
#      machine/posix/os_module.c).  That attach used to be refused.
#   2. A publisher that is stopped during its image build leaves no unfinished
#      image and no lock: the next one publishes.  So does one after the lock
#      directory an older fpr left (compiler/Publish.hs, withPublisher).
#   3. A second publisher waits for the one that is running.
#   4. A publisher that is killed outright leaves no lock either.
H = use "helpers".
text s = unwrap (Utf8.encode s).
# H.writeFile creates; replacing a file removes it first
replace path s = ProcessResult c _ e = unwrap (Proc.runNow (ProcessSpec ["rm","-f",path] "" [] "" 5000));
  if c == 0 then H.writeFile path (text s) else error "rm {path}: {e}".
# in the work directory: (exit, stdout + stderr)
run work env argv = ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec argv work env "" 300000)); (c, o + e).
expect what ok out = if ok then Unit else error "publish-reload: {what}:\n{out}".
view tag = "profile base.\nlabel : Int -> String .\nlabel n = \"{tag}:\{n}\".\n".
# Start `fpr publish view.fpr` ($1 is fpr) and wait until its image build has
# begun: the unfinished image is in the store, and for as long as the build
# takes the publisher holds the lock.  The wait gives up after a minute.
begun = String.join "\n" [
  "\"$1\" publish view.fpr >publisher.out 2>&1 & pid=$!",
  "n=0",
  "until ls .fpr/store/*.module-build >/dev/null 2>&1; do",
  "  n=$((n+1))",
  "  if [ $n -gt 6000 ]; then echo 'the image build never began'; cat publisher.out; exit 9; fi",
  "  if ! kill -0 $pid 2>/dev/null; then echo 'the publisher ended before its image build'; cat publisher.out; exit 8; fi",
  "  sleep 0.01",
  "done"].
stopped = String.join "\n" [begun,
  "kill -TERM $pid",
  "wait $pid",
  "if ls .fpr/store/*.module-build >/dev/null 2>&1; then echo 'an unfinished image was left:'; ls .fpr/store; exit 7; fi",
  "echo stopped"].
waited = String.join "\n" [begun,
  "\"$1\" publish --stored view >second.out 2>&1; second=$?",
  "wait $pid; first=$?",
  "echo \"first $first second $second\"",
  "cat publisher.out second.out"].
# The build of a killed publisher is nobody's to stop: it ends by itself within
# a second or two, and writes only the unfinished image it was given.
killed = String.join "\n" [begun, "kill -KILL $pid", "wait $pid", "echo killed"].
>! root = H.root Unit; work = tempDir "fpr-publish-reload";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  fpr = "{root}/fpr";
  sh = fn script -> run work env ["sh","-c",script,"sh",fpr];
  # 1. two publications, then a program that goes back and forth between them
  _ = H.writeFile "{work}/view.fpr" (text (view "v1"));
  (c1, o1) = run work env [fpr,"publish","view.fpr"];
  _ = replace "{work}/view.fpr" (view "v2");
  (c2, o2) = run work env [fpr,"publish","view.fpr"];
  _ = expect "two publications" (c1 == 0 and c2 == 0 and String.contains "published view.v1.1" o2) (o1 + o2);
  (cj, journals) = sh "ls \"$PWD\"/.fpr/publications.*.tsv";
  journal = String.trim journals;
  _ = expect "one publication journal" (cj == 0 and List.len (String.lines journal) == 1) journals;
  (c3, o3) = run work env [fpr,"build","{root}/tests/livereload_back.fpr","-o","{work}/back"];
  _ = expect "build tests/livereload_back.fpr" (c3 == 0) o3;
  (c4, o4) = run work (List.append env [("FPR_RELOAD_JOURNAL",journal)]) ["{work}/back"];
  _ = expect "back to a version the program has loaded" (c4 == 0 and String.contains "back and forth passed: v1:7" o4) o4;
  # 2. stopped during the image build of v3
  _ = replace "{work}/view.fpr" (view "v3");
  (c5, o5) = sh stopped;
  _ = expect "a publisher stopped during its image build" (c5 == 0 and String.contains "stopped" o5) o5;
  (c6, o6) = run work env ["mkdir",".fpr/publication.lock"];
  (c7, o7) = run work env [fpr,"publish","view.fpr"];
  _ = expect "the publication after a stopped one, past an older fpr's lock directory" (c6 == 0 and c7 == 0 and String.contains "published view.v1.2" o7) (o6 + o7);
  # 3. a second publisher while the first builds the image of v4
  _ = replace "{work}/view.fpr" (view "v4");
  (c8, o8) = sh waited;
  _ = expect "a second publisher waits for the first" (c8 == 0 and String.contains "first 0 second 0" o8
        and String.contains "publish: waiting for the publisher that is running in this project" o8
        and String.contains "published view.v1.3" o8) o8;
  # 4. killed during the image build of v5
  _ = replace "{work}/view.fpr" (view "v5");
  (c9, o9) = sh killed;
  (c10, o10) = run work env [fpr,"publish","view.fpr"];
  _ = expect "the publication after a killed publisher" (c9 == 0 and String.contains "killed" o9 and c10 == 0 and String.contains "published view.v1.4" o10) (o9 + o10);
  print "publish-reload: PASS".
