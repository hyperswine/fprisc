# Short cross-assembler smoke on pushes, rotating corpus on the nightly.
H = use "../sol-checks/helpers".
probes root dir seed count flags =
  argv = ["runghc","-icompiler","-itests/asm-probes","tests/asm-probes/Main.hs","--all-targets",
          "--seed",seed,"--count",count,"--out",dir] + flags;
  ProcessResult code out err = H.call argv [("FPR_HOME",root)] 1200000;
  if code == 0 then print out else error "{out}{err}".
>! root = H.root Unit;
   nightly = H.full Unit;
   dir = H.envOr "ASM_OUT" "build/asm-ci";
   seed = if nightly then H.envOr "ASM_SEED" "0" else "16";
   probes root dir seed (if nightly then "32" else "1") [];
   probes root "{dir}/composed" seed (if nightly then "32" else "2") ["--composed"].
