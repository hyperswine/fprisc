# Device execution is optional on CI. Check every row even on fallback.
H = use "helpers".
checkBackend root mode =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec
    ["{root}/fpr","sol","tests/sol-checks/fixtures/metal-map.sol"] root
    [("FPR_HOME",root),("SOL_METAL_MAP",mode),("SOL_JIT","1"),("SOL_GPU","1"),("SOL_METAL_TRACE","1")] "" 120000));
  if code == 0 and String.trim out == "metal-map: PASS" then print "{mode} {out}{err}"
  else error "metal-map {mode} failed {code}: {out}{err}".
>! _ = List.map (checkBackend (H.root Unit)) ["cpu","metal","auto"];
  print "metal-map backend checks: PASS".
