# A cross-actor free publishes with CAS. An ordinary load often emits the
# same assembly as a relaxed load, so check LLVM IR inside fpr_alloc itself.
H = use "helpers".
scan (inside, seen) line =
  if String.startsWith "define " line then (String.contains "@fpr_alloc(" line, seen)
  else if String.startsWith "\}" line then (False, seen)
  else (inside, seen or (inside and String.contains "load atomic " line and String.contains " monotonic" line)).
>! work = tempDir "fpr-allocator-bucket";
  ir = "{work}/runtime.ll";
  ProcessResult code _ err = H.call ["clang","-O2","-DFPR_POSIX","-DFPR_BOOT_HARTS",
    "-Iruntime","-Imachine/posix","-Imachine/unix","-S","-emit-llvm","runtime/runtime.c","-o",ir] [] 60000;
  _ = if code == 0 then Unit else error err;
  (_, atomic) = List.fold scan (False, False) (String.lines (readPath ir));
  _ = if atomic then Unit else error "fpr_alloc must probe the free bucket with a relaxed atomic load";
  # Route constructor cells through the C window, including actor switches.
  root = H.root Unit;
  ProcessResult status out why = H.call ["{root}/fpr","run","tests/bump_alloc/actors.fpr"]
    [("FPR_HOME",root),("FPR_NO_BUMP_ALLOC","1"),("FPR_NO_RUN_CACHE","1")] 90000;
  if status == 0 and String.trim out == "bumpactors 288038818000" then print "atomic bucket probe and actor allocation PASS"
  else error "actor allocation exited {status}: {out}{why}".
