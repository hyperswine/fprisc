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
  _ = if rc == 0 and Str.trim text == "region close 42" then Unit else error "{text}{log}";
  if mode == "1" then
    (if Str.contains "region loop closes=8 adopted=0 selective=6 managed_copy_bytes=" log
        and not (Str.contains "selective=6 managed_copy_bytes=0" log)
     then Unit else error "missing region counters {log}")
  else if Str.contains "managed_copy_bytes=" log then error "unexpected region counters {log}" else Unit.
>! root = H.root Unit; work = tempDir "region-close";
  _ = check root work "1";
  _ = check root work "0";
  print "region close and profiling passed".
