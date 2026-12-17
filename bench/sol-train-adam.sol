# Full-batch regression. Target j is the mean of input columns 2j and 2j+1.
# Mode is selected with SOL_ML_BACKEND=cpu, gles or auto. Trial zero warms up.
M = use "../sol/lib/ml".
draw scale state i =
  (s,xs) = state;
  next = (s * 48271) % 2147483647;
  (next,(F32.ofInt next / 1073741824f - 1f) * scale :: xs).
values seed scale count =
  (last,xs) = List.fold (draw scale) (seed,[]) (List.range 1 count);
  xs.
pairs : (xs : List F32 | measure xs) -> List F32 -> List F32 .
pairs xs acc = case xs of
    a :: b :: more -> pairs more ((0.5f * (a + b)) :: acc)
  | _ -> List.rev acc.
dataSet rows k seed =
  xs = values seed 1f (rows * k);
  (M.fromList [rows,k] xs,M.fromList [rows,k / 2] (pairs xs [])).
loss op x y (w,b,v,c) = M.mse (M.mlp op w b v c x) y.
# Optional verification dump, outside timing. Four little-endian FP32
# tensors in W, b, V, c order on x86-64.
encode t = Hex.encode (Packed.floats (M.toList t)).
dump (w,b,v,c) = print "PARAMS,{encode w}{encode b}{encode v}{encode c}".
benchmark spec =
  (k,op) = spec;
  h = 2 * k;
  n = k / 2;
  (x,y) = dataSet 256 k 1777;
  (testX,testY) = dataSet 128 k 3821;
  w = M.fromList [k,h] (values 2017 0.05f (k * h));
  v = M.fromList [h,n] (values 317 0.04f (h * n));
  b = M.fill [h] 0f;
  c = M.fill [n] 0f;
  before = loss op x y (w,b,v,c);
  held = loss op testX testY (w,b,v,c);
  trial = fn i ->
    start = Sys.mtime Unit;
    params = M.trainAdam op 24 0.002f x y w b v c;
    ticks = Sys.mtime Unit - start;
    after = loss op x y params;
    test = loss op testX testY params;
    _ = if ticks > 0 and after >= 0f and after < before and test >= 0f and test < 100f then Unit else error "training failed";
    _ = if args Unit == ["verify"] then dump params else Unit;
    print "TRAIN,{k},{h},{n},{op},{i},{ticks},{F32.str before},{F32.str after},{F32.str held},{F32.str test}";
  _ = List.map trial (List.range 0 (if args Unit == ["smoke"] or args Unit == ["verify"] then 0 else 3));
  Unit.
>! _ = List.map benchmark [(128,1),(256,2),(512,1)]; Unit.
