# Fit three models on deterministic synthetic data, then time batched inference.
# Only the Vector.Lin.map call is timed. Each model accepts raw integer samples.
linear : Int -> Int -> Int -> Int .
linear w b x = w * x + b.
fitLine xs =
  # Symmetric x makes the two least squares equations independent.
  y = fn x -> 3 * x + 17 + (x * x % 5) - 2;
  xy = List.sum (List.map (fn x -> x * y x) xs);
  xx = List.sum (List.map (fn x -> x * x) xs);
  (xy / xx, List.sum (List.map y xs) / List.len xs).

quadratic : F64 -> F64 -> F64 -> Int -> F64 .
quadratic a b c raw =
  x = Num.div raw 524288;
  (a * x + b) * x + c.
fitCurve xs =
  # Solve the normal equations for y in units of 1/256, x in units of 1/8.
  y = fn i -> 5 * i * i - 16 * i + 96 + (i * i % 3) - 1;
  n = List.len xs;
  xx = List.sum (List.map (fn i -> i * i) xs);
  xxxx = List.sum (List.map (fn i -> i * i * i * i) xs);
  sy = List.sum (List.map y xs);
  xy = List.sum (List.map (fn i -> i * y i) xs);
  xxy = List.sum (List.map (fn i -> i * i * y i) xs);
  det = n * xxxx - xx * xx;
  (Num.div (n * xxy - xx * sy) (4 * det), Num.div xy (32 * xx),
   Num.div (xxxx * sy - xx * xxy) (256 * det)).

# Eight fixed Cauchy radial basis functions. Fit signed class counts per
# prototype on even coordinates, then classify unseen odd coordinates.
positive x = (x >= (0 - 384) and x < (0 - 128)) or (x >= 128 and x < 384).
weight center =
  vote = fn i ->
    if positive (center + 2 * i) then 1 else 0 - 1;
  List.sum (List.map vote (List.range (0 - 32) 31)).
rbf : Int -> Int -> Int -> Int -> Int -> Int -> Int -> Int -> Int -> Int .
rbf a b c d e f g h raw =
  x = raw / 1024;
  u = x + 448; v = x + 320; w = x + 192; z = x + 64;
  p = x - 64; q = x - 192; r = x - 320; s = x - 448;
  a * (1048576 / (4096 + u * u)) + b * (1048576 / (4096 + v * v))
  + c * (1048576 / (4096 + w * w)) + d * (1048576 / (4096 + z * z))
  + e * (1048576 / (4096 + p * p)) + f * (1048576 / (4096 + q * q))
  + g * (1048576 / (4096 + r * r)) + h * (1048576 / (4096 + s * s)).
trial label showValue model n i =
  lo = 0 - n / 2;
  input = Vector.Lin.range lo (lo + n - 1);
  start = Sys.mtime Unit;
  predictions = Vector.Lin.map model input;
  ticks = Sys.mtime Unit - start;
  ix = (i * 104729) % n;
  (got, rest) = Vector.Lin.get ix predictions;
  _ = Vector.Lin.free rest;
  sample = showValue got;
  if sample == showValue (model (lo + ix)) then print "{label} {n} {i} {ticks} {sample}"
  else error "prediction mismatch in {label}".
sweep label showValue model reps n =
  _ = List.map (trial label showValue model n) (List.range 1 reps); Unit.
> (w,bias) = fitLine (List.range (0 - 32) 32);
  (a,b,c) = fitCurve (List.range (0 - 8) 8);
  classifier = rbf (weight (0 - 448)) (weight (0 - 320)) (weight (0 - 192)) (weight (0 - 64))
    (weight 64) (weight 192) (weight 320) (weight 448);
  score = fn i -> if (classifier ((2 * i + 1) * 1024) > 0) == positive (2 * i + 1) then 1 else 0;
  correct = List.sum (List.map score (List.range (0 - 256) 255));
  _ = print "fit linear {w} {bias} quadratic {a} {b} {c} rbf {correct}/512";
  smoke = args Unit == ["smoke"];
  sizes = if smoke then [1033] else [1024,4096,32768,131072,524288,1048576];
  reps = if smoke then 3 else if args Unit == ["sustained"] then 120 else 25;
  _ = List.map (sweep "linear" str (linear w bias) reps) sizes;
  _ = List.map (sweep "quadratic" F64.str (quadratic a b c) reps) sizes;
  _ = List.map (sweep "rbf" str classifier reps) sizes;
  Unit.
