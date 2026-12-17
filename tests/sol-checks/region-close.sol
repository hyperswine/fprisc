# Build against the same cache twice. Profiling affects the runtime objects
# and must not leak into the next ordinary build.
H = use "helpers".
check root work mode =
  bin = "{work}/close";
  env = [("FPR_HOME",root),("FPR_REGION_PROFILE",mode)];
  ProcessResult code out err = H.call ["{root}/fpr","build","--with","{root}/tests/base/regionclose.c",
    "{root}/tests/base/regionclose.fpr","-o",bin] env 180000;
  _ = if code == 0 then Unit else error "{out}{err}";
  ProcessResult rc text log = H.call [bin] [] 30000;
  _ = if rc == 0 and String.trim text == "region close 42" then Unit else error "{text}{log}";
  if mode == "1" then
    (if String.contains "region loop closes=14 adopted=2 selective=12 managed_copy_bytes=" log
        and String.contains "region delayed=1 shared_hits=1" log
        and not (String.contains "selective=12 managed_copy_bytes=0" log)
     then Unit else error "missing region counters {log}")
  else if String.contains "managed_copy_bytes=" log or String.contains "shared_hits=" log then error "unexpected region counters {log}" else Unit.
>! root = H.root Unit; work = tempDir "region-close";
  ProcessResult rc out err = H.call ["{root}/fpr","compile","--system=posix",
    "{root}/tests/base/regionclose.fpr","{work}/loop.s"]
    [("FPR_HOME",root),("FPR_TYPED_IR","regions")] 60000;
  _ = if rc == 0 and String.contains "region-cost $loop.in.turn " (out + err)
      then Unit else error "missing loop cost report {out}{err}";
  _ = check root work "1";
  _ = check root work "0";
  bin = "{work}/feedback";
  ProcessResult code msg why = H.call ["{root}/fpr","build","{root}/tests/base/regionfeedback.fpr","-o",bin]
    [("FPR_HOME",root),("FPR_REGION_PROFILE","1"),("FPR_COMPACT_CELLS","1")] 180000;
  _ = if code == 0 then Unit else error "{msg}{why}";
  ProcessResult status result counters = H.call [bin] [] 30000;
  _ = if status == 0 and String.trim result == "100" and String.contains "region delayed=" counters
      and not (String.contains "region delayed=0 " counters)
      then Unit else error "no compiler-driven feedback {result}{counters}";
  print "region close and profiling passed".
