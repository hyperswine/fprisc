# Short cross-assembler smoke on pushes, rotating corpus on the nightly.
H = use "../sol-checks/helpers".
>! root = H.root Unit;
   nightly = H.full Unit;
   seed = if nightly then H.envOr "ASM_SEED" "0" else "16";
   argv = ["runghc","-itests/asm-probes","tests/asm-probes/Main.hs","--all-targets",
           "--seed",seed,"--count",if nightly then "32" else "1","--out",H.envOr "ASM_OUT" "build/asm-ci"];
   ProcessResult code out err = H.call argv [("FPR_HOME",root)] 1200000;
   if code == 0 then print out else error "{out}{err}".
