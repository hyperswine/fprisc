# Check both returned vector ownership and generated code on cross targets.
H = use "helpers".
compile compiler env src work target =
  file = "{work}/{target}.s";
  ProcessResult rc out err = H.call [compiler,"compile","--target={target}",src,file] env 90000;
  if rc == 0 then readPath file else error "{target}: {out}{err}".
body asm name =
  case List.filter (fn s -> String.startsWith " fn {name} (arity " s) (String.split 35 asm) of
    [s] -> s
  | _ -> error "missing function {name}".
check asm name =
  s = body asm name;
  if String.contains "fpr_alloc" s or String.contains "fpr_apply" s or String.contains "fpr_fn_ops" s
  then error "unexpected allocation or dispatch in {name}" else Unit.
run compiler env src exe =
  ProcessResult bc bo be = H.call [compiler,"build",src,"-o",exe] env 300000;
  _ = (if bc == 0 then Unit else error "{bo}{be}");
  ProcessResult rc out err = H.call [exe] env 60000;
  if rc == 0 and out == "once\nok 2.5 9\n4 4 7 7 1.5\n41 3 6\n5\n" then Unit else error "{out}{err}".
>! root = H.root Unit;
  work = tempDir "fpr-optimizer";
  compiler = H.envOr "FPRC" "{root}/fpr";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  src = "{root}/tests/rv32/optimizer_probes.fpr";
  rv = compile compiler env src work "rv32";
  _ = check rv "branch";
  _ = check rv "dict";
  _ = check rv "nested";
  constants = body rv "constants";
  _ = (if String.contains "fpr_fn_enabledFlag" constants or String.contains "fpr_fn_factor" constants or String.contains "fpr_fn_greeting" constants then error "constant call survived" else Unit);
  _ = (if String.contains "vspec_pipeline" (body rv "guarded") then error "division may trap before the fold" else Unit);
  control = tempDir "fpr-unoptimized";
  off = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{control}/cache"),("FPR_NO_VEC_FUSE","1"),("FPR_NO_LOCAL_PRODUCTS","1")];
  disabled = compile compiler off src control "rv32";
  _ = (if String.contains "vspec_pipeline" disabled then error "vector opt-out ignored" else Unit);
  _ = (if String.contains "fpr_alloc" (body disabled "branch") then Unit else error "local product control lost its allocation");
  arm = compile compiler env src work "a64mac";
  _ = (if String.contains "bl _fpr_fn__x24worker_x2eret2_x2e_x24variant_x2emaybeFloat" arm then Unit else error "missing private variant worker");
  _ = (if String.contains "vspec_pipeline" arm then Unit else error "missing captured map/fold pipeline");
  _ = run compiler env src "{work}/on";
  _ = run compiler off src "{control}/off";
  print "optimizer probes PASS".
