# Time a completed map in 100 ns ticks. Read a result after every call.
# Set SOL_MAP_CORES=1 for the original single-core baseline. Trace separately.
unsafe program.
affine : Int -> Int -> Int .
affine a x = x * a + 17.
scale : Int -> Int -> Int .
scale a x = (x * a - 31) / 7.
mix : Int -> Int -> Int .
mix a x =
  y = (x * a - 13) / 7;
  z = (y * 13 + 203) / 17;
  w = (z * 17 - 407) / 19;
  (w * 19 + 23) / 29.
dense : Int -> Int -> Int .
dense a x =
  y = (x * a - 13) / 7;
  z = (y * 13 + 203) / 17;
  w = (z * 17 - 407) / 19;
  b = (w * 19 + 23) / 29;
  c = (b * 29 - 43) / 31;
  d = (c * 31 + 73) / 37;
  e = (d * 37 - 191) / 41;
  (e * 41 + 201) / 43.
trial label f n i =
  a = 5 + (i % 3);
  input = Vector.Lin.range 0 (n - 1);
  start = Sys.mtime Unit;
  output = Vector.Lin.map (f a) input;
  ticks = Sys.mtime Unit - start;
  (last, v) = Vector.Lin.get (n - 1) output;
  _ = Vector.Lin.free v;
  if last == f a (n - 1) then print "{label} {n} {i} {ticks} {last}" else error "wrong map".
sweep label f n = _ = List.map (trial label f n) (List.range 1 25); Unit.
sizes label f =
  ns = if args Unit == ["holdout"] then [8192,32768,98304,196608,393216,786432] else [4096,16384,65536,131072,262144,524288,1048576];
  _ = List.map (sweep label f) ns; Unit.
main =
  _ = sizes "affine" affine;
  _ = sizes "scale" scale;
  _ = sizes "mix" mix;
  sizes "dense" dense.
