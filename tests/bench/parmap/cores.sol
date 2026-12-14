# Sys.mtime reports 100 ns ticks. Compare SOL_MAP_CORES=1,2,4,10,auto
# with SOL_METAL_MAP=cpu and again with normal GPU selection.
affine : Int -> Int .
affine x = x * 7 + 17.
dense : Int -> Int .
dense x =
  y = (x * 7 - 13) / 7;
  z = (y * 13 + 203) / 17;
  w = (z * 17 - 407) / 19;
  b = (w * 19 + 23) / 29;
  c = (b * 29 - 43) / 31;
  d = (c * 31 + 73) / 37;
  e = (d * 37 - 191) / 41;
  (e * 41 + 201) / 43.
report label f n i ticks got =
  if got == f (n - 1) then print "{label} {n} {i} {ticks} {got}" else error "map mismatch".
vectorTrial label f n i =
  input = Vector.Lin.range 0 (n - 1);
  start = Sys.mtime Unit;
  output = Vector.Lin.map f input;
  ticks = Sys.mtime Unit - start;
  (last, v) = Vector.Lin.get (n - 1) output;
  _ = Vector.Lin.free v;
  report label f n i ticks last.
listTrial label f n i =
  input = List.range 0 (n - 1);
  start = Sys.mtime Unit;
  output = List.map f input;
  last = output ! (n - 1);
  ticks = Sys.mtime Unit - start;
  report label f n i ticks last.
sweep trial label f reps n = _ = List.map (trial label f n) (List.range 1 reps); Unit.
> vs = [64,1024,4096,8192,16384,32768,65536,131072,262144,524288,1048576];
  ls = [64,1024,4096,16384,65536];
  _ = List.map (sweep vectorTrial "v-affine" affine 21) vs;
  _ = List.map (sweep vectorTrial "v-dense" dense 21) vs;
  _ = List.map (sweep listTrial "l-affine" affine 11) ls;
  _ = List.map (sweep listTrial "l-dense" dense 11) ls;
  Unit.
