# dispatch.sol — the Vec dispatch lattice: interp -> JIT -> GPU.
# Gates per tier: availability, purity (GLSL-translatable = the safe
# arithmetic fragment), exactness (f64 column only — on a KNum column
# `/` is IEEE double division in ALL THREE tiers), n >= SOL_GPU_MIN.
# The checksum must be IDENTICAL whichever tier fires.
poly x = x * x / 7.0 + x - 3.0 .
plus : F64 -> F64 -> F64 .
plus a b = a + b .
fill : (Vector 1 _) -> (i : Int | measure (lim - i)) -> (lim : Int) -> (Vector 1 _) .
fill v i lim | i > lim = v.
fill v i lim = fill (Vector.Lin.push (Num.sqrt (F64.ofInt (i * i))) v) (i + 1) lim.

> xs = fill (Vector.Lin.new Unit) 1 120000;
  ys = Vector.Lin.map poly xs;
  (s, ys2) = Vector.Lin.fold plus 0.0 ys;
  u = print "dispatch: checksum = {s}";
  Vector.Lin.free ys2 .
