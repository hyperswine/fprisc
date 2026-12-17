# Set SOL_ML_TRACE=1 to print kernel nanoseconds, including MPS copies
# and synchronization. Run separately with SOL_ML_BACKEND=cpu, metal, auto.
M = use "../sol/lib/ml".
trial n =
  a = M.fill [n,n] 0.5f;
  b = M.fill [n,n] 0.25f;
  want = F32.ofInt n * 0.125f;
  _ = List.map (fn i ->
    result = M.matmul a b;
    mean = M.mean result;
    if mean > want * 0.99f and mean < want * 1.01f then Unit else error "bad mean at {n}") (List.range 0 8);
  print "checked {n}".
>! _ = List.map trial [128,512,1024,2048,2560,3072]; Unit.
