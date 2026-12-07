Row = {key : Int, val : Int}.
mkRow i = {key = i, val = i * 7 - (i / 13) * 13}.
fill : unsafe (Vector _) -> Int -> Int -> (Vector _) .
fill v i lim | i > lim = v.
fill v i lim = fill (Vector.push (mkRow i) v) (i + 1) lim.
plus a b = a + b.
> v = fill (Vector.new Unit) 1 200000;
  hot = Vector.filter (fn r -> r.val > 500000) v;
  (n, hot2) = Vector.len hot;
  scores = Vector.map (fn r -> r.key + r.val * 2) hot2;
  (total, s2) = Vector.fold plus 0 scores;
  u = print "kept {n}, total {total}";
  Vector.free s2.
