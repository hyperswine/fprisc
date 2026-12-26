# Intent: private register returns and the tp-relative allocator are
# independent. A plain RV32 build has neither QOS contract.
H = use "helpers".
compile root work name target flags =
  file = "{work}/{name}.s";
  compiler = H.envOr "FPRC" "{root}/fpr";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_QOS_NATIVE_OPT","1")] + flags;
  ProcessResult rc out err = H.call ([compiler,"compile"] + target + ["--target=rv32","--prelude={root}/core/prelude.fpr","{root}/tests/rv32/qos_native.fpr",file]) env 90000;
  if rc == 0 then readPath file else error "{name}: {out}{err}".
expect asm returns bump =
  if String.contains "worker.ret2.$variant.wrap" asm != returns then error "unexpected RV32 result convention"
  else if String.contains "fpr_alloc_save_local:" asm != bump then error "unexpected RV32 allocation convention"
  else Unit.
>! root = H.root Unit;
  work = tempDir "qos-native-opt";
  native = ["--system=qos-native"];
  trial = compile root work "trial" native [];
  _ = expect trial True True;
  _ = (if String.contains "# fn carry$typespec$" trial then Unit else error "checked forwarding did not specialize");
  tagged = compile root work "tagged" native [("FPR_NO_TYPE_SPEC","1")];
  _ = (if String.contains "# fn carry$typespec$" tagged then error "transport opt-out ignored" else Unit);
  _ = expect (compile root work "noalloc" native [("FPR_NO_BUMP_ALLOC","1")]) True False;
  _ = expect (compile root work "noreturn" native [("FPR_NO_PAIR_RETURNS","1")]) False True;
  _ = expect (compile root work "plain" [] []) False False;
  print "QOS Native RV32 compiler gates PASS".
