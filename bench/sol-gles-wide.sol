# FP32 forward pass only. Binary fractions keep all sums exact through width 512.
M = use "../sol/lib/ml".
matrix rows n seed =
  cell = fn i -> F32.ofInt (((i * 48271 + seed) % 65521) % 7 - 3) / 32f;
  M.fromList [rows,n] (List.map cell (List.range 0 (rows * n - 1))).
runWidth n =
  x = matrix 256 n 179;
  w = matrix n n 317;
  v = matrix n n 673;
  b = M.fill [n] 0.03125f;
  split = args Unit == ["split"];
  forward = fn i ->
    if split then M.bias (M.matmul (M.relu (M.bias (M.matmul x w) b)) v) b
    else M.mlp 1 w b v b x;
  trial = fn i ->
    start = Sys.mtime Unit;
    out = forward i;
    ticks = Sys.mtime Unit - start;
    digest = Hex.encode (Sha256.bytes (Packed.floats (M.toList out)));
    print "WIDE,{n},{i},{ticks},{digest}";
  _ = List.map trial (List.range 0 7);
  Unit.
>! _ = List.map runWidth [32,64,128,256,512]; Unit.
