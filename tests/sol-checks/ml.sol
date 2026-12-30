# Compare the interpreter, native JIT and optional device path. CPU-only
# machines must give the same results when Metal is requested.
H = use "helpers".
trial root mode jit file argsList =
  unwrap (Proc.runNow (ProcessSpec
    (List.append ["{root}/fpr","sol",file] argsList) root
    [("FPR_HOME",root),("SOL_ML_BACKEND",mode),("SOL_JIT",jit),("SOL_GPU","1"),("SOL_ML_TRACE","1")] "" 120000)).
check root pair =
  (mode,jit) = pair;
  ProcessResult code out err = trial root mode jit "tests/sol-checks/fixtures/ml.sol" [];
  ProcessResult ac ao ae = trial root mode jit "tests/sol-checks/fixtures/ml-adam.sol" [];
  _ = if ac == 0 and ao == "Adam PASS\n" then Unit else error "Adam {mode} jit={jit}: {ao}{ae}";
  if code == 0 and out == "ml PASS\n" then Unit else error "ml {mode} jit={jit}: {out}{err}".
invalid root pair =
  (name,why) = pair;
  ProcessResult code out err = trial root "cpu" "0" "tests/sol-checks/fixtures/ml-invalid.sol" [name];
  if code != 0 and String.contains why (out + err) then Unit else error "ml accepted invalid {name}: {out}{err}".
# The portable product must give the plain loop's bits from every kernel and
# thread count. Hosts with their own BLAS ignore both settings.
product root env =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec
    ["{root}/fpr","sol","tests/sol-checks/fixtures/ml-mm.sol"] root
    (List.append [("FPR_HOME",root),("SOL_ML_BACKEND","cpu")] env) "" 120000));
  if code == 0 then out else error "matmul digest: {out}{err}".
>! root = H.root Unit;
  _ = List.map (check root) [("cpu","0"),("cpu","1"),("auto","1"),("metal","1")];
  digests = List.map (product root) [[("SOL_ML_KERNEL","plain"),("SOL_ML_THREADS","1")],[("SOL_ML_THREADS","1")],[("SOL_ML_THREADS","3")]];
  _ = if List.all (fn d -> d == digests ! 0) digests then Unit else error "matmul kernels disagree: {digests}";
  _ = List.map (invalid root) [("shape","reshape changes"),("bytes","wrong cell count"),("inner","inner dimensions"),("buffer","invalid packed"),("dense","invalid packed"),("activation","invalid activation"),("bits","invalid packed"),
    ("adamBuffer","invalid packed"),("product","invalid packed"),("adamCells","invalid packed"),("adamShape","training shape mismatch"),("adamRate","invalid training options")];
  ProcessResult c o e = trial root "auto" "1" "sol/examples/mixed-training.sol" [];
  if c == 0 then print "Sol packed ML and training PASS" else error "training: {o}{e}".
