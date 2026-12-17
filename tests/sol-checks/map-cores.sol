H = use "helpers".
trial root jit cores argsList =
  unwrap (Proc.runNow (ProcessSpec
    (List.append ["{root}/fpr","sol","tests/sol-checks/fixtures/map-cores.sol"] argsList) root
    [("FPR_HOME",root),("SOL_MAP_CORES",cores),("SOL_JIT",jit),("SOL_GPU","0")] "" 120000)).
checkMode root expected mode =
  ProcessResult code out err = trial root "1" mode [];
  ProcessResult z _ ze = trial root "1" mode ["zero"];
  if code == 0 and out == expected and z != 0 and String.contains "division by zero" ze
  then Unit else error "map-cores {mode}: {err} {ze}".
>! root = H.root Unit;
  ProcessResult code out err = trial root "0" "1" [];
  _ = if code == 0 then Unit else error err;
  _ = List.map (checkMode root out) ["1","4","auto"];
  print "map-cores: PASS".
