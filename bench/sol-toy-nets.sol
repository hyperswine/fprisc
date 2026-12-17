# FP32 toy networks. From the FP-RISC root run
# SOL_ML_BACKEND=cpu ./fpr sol bench/sol-toy-nets.sol
# Append smoke for a single seed. Timers are 100 ns ticks.
M = use "../sol/lib/ml".

# The two midpoint grids (16 and 20 per side) share no coordinates.
coord n i = F32.ofInt (2 * i + 1 - n) / F32.ofInt n.
grid n =
  ids = List.range 0 (n * n - 1);
  List.map (fn i -> (coord n (i % n),coord n (i / n))) ids.
inputs n points =
  rows = List.map (fn p -> (x,y) = p; [x,y]) points;
  M.fromList [n * n,2] (List.concat rows).
signed yes = if yes then 1f else -1f.
target task point =
  (x,y) = point;
  if task == "product" then x * y
  else if task == "xor" then signed (x * y < 0f)
  else signed (x * x + y * y < 0.64f).
labels task points = M.fromList [List.len points,1] (List.map (target task) points).

# Deterministic Park-Miller sequence. Biases start at zero.
draw pair i =
  (s,xs) = pair;
  next = (s * 48271) % 2147483647;
  (next,(F32.ofInt next / 1073741824f - 1f) :: xs).
layer seed rows cols =
  (s,xs) = List.fold draw (seed,[]) (List.range 1 (rows * cols));
  w = M.fromList [rows,cols] xs;
  b = M.fill [cols] 0f;
  (w,b,M.adamInit w,M.adamInit b).
applyLayer params x =
  (w,b,m,v) = params;
  M.dense w b x.
update params x d =
  (w,b,m,v) = params;
  (nw,nm) = M.adam 0.03f w (M.matmul (M.transpose x) d) m;
  (nb,nv) = M.adam 0.03f b (M.columnSums d) v;
  (nw,nb,nm,nv).
activation kind = if kind == "relu" then 1 else 2.
backward kind a g =
  if kind == "relu" then M.reluBackward a g
  else M.mul g (M.shift 1f (M.scale (-1f) (M.mul a a))).
forward kind params x =
  (first,last) = params;
  if kind == "linear" then applyLayer last x
  else
    (w,b,m,u) = first;
    (v,c,r,s) = last;
    M.mlp (activation kind) w b v c x.
grad pred y = M.scale (2f / 256f) (M.sub pred y).
step kind x y params i =
  (first,last) = params;
  if kind == "linear" then (first,update last x (grad (applyLayer last x) y))
  else
    (weights,bias,optW,optB) = first;
    a = M.denseAct (activation kind) weights bias x;
    d = grad (applyLayer last a) y;
    (w,b,m,v) = last;
    dz = backward kind a (M.matmul d (M.transpose w));
    (update first x dz,update last a d).

correct pred y =
  pairs = List.zip (M.toList pred) (M.toList y);
  List.sum (List.map (fn pair -> (p,t) = pair; if (p > 0f) == (t > 0f) then 1 else 0) pairs).
trial task x y testX testY seed config =
  (kind,h) = config;
  init = (layer seed 2 h,layer (seed + 997) (if h == 0 then 2 else h) 1);
  before = M.mse (forward kind init x) y;
  epochs = List.range 1 160;
  start = Sys.mtime Unit;
  fit = List.fold (step kind x y) init epochs;
  trainTicks = Sys.mtime Unit - start;
  after = M.mse (forward kind fit x) y;
  pred = forward kind fit testX;
  loss = M.mse pred testY;
  hits = if task == "product" then 0 - 1 else correct pred testY;
  reps = List.range 1 100;
  t = Sys.mtime Unit;
  result = List.fold (fn prev i -> forward kind fit testX) pred reps;
  inferTicks = Sys.mtime Unit - t;
  _ = if M.mse result pred == 0f and after <= before and loss < 10f and trainTicks > 0 and inferTicks > 0 then Unit else error "invalid run {task} {kind} {h}";
  print "NN,{task},{kind},{h},{seed},{F32.str before},{F32.str after},{F32.str loss},{hits},{trainTicks},{inferTicks}".

models = [("linear",0),("relu",8),("tanh",8),("relu",32),("tanh",32)].
sweep trainPts testPts x testX task =
  y = labels task trainPts;
  testY = labels task testPts;
  many = fn seed -> List.map (trial task x y testX testY seed) (if seed % 2 == 0 then List.rev models else models);
  _ = many 101;
  if (args Unit) == ["smoke"] then Unit else
    _ = List.map many [202,303,404,505,606]; Unit.
>! trainPts = grid 16;
  testPts = grid 20;
  x = inputs 16 trainPts;
  testX = inputs 20 testPts;
  _ = List.map (sweep trainPts testPts x testX) ["xor","circle","product"];
  Unit.
