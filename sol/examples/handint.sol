# handint.sol — handJIT over an INT column: guards desugar to the same
# CIf-over-comparison the hand emitter compiles; int / is quot (idiv),
# matching the interpreter's arith exactly.
step x | x > 500 = x * 3 - 7 .
step x = x / 2 + 1 .
plus a b = a + b .
fill : unsafe (Vector 1 _) -> Int -> Int -> (Vector 1 _) .
fill v i lim | i > lim = v.
fill v i lim = fill (Vector.Lin.push (i * 13) v) (i + 1) lim.

> xs = fill (Vector.Lin.new Unit) 1 90000;
  ys = Vector.Lin.map step xs;
  (s, ys2) = Vector.Lin.fold plus 0 ys;
  u = print "handint: checksum = {s}";
  Vector.Lin.free ys2 .
