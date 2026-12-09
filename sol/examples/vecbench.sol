Row = Record {key : Int, val : Int}.
mkRow i = {key = i, val = i * 7 - (i / 13) * 13}.
fill : unsafe (Vector 1 _) -> Int -> Int -> (Vector 1 _) .
fill v i lim | i > lim = v.
fill v i lim = fill (Vector.Lin.push (mkRow i) v) (i + 1) lim.
plus a b = a + b.
> v = fill (Vector.Lin.new Unit) 1 200000;
  hot = Vector.Lin.filter (fn r -> r.val > 500000) v;
  (n, hot2) = Vector.Lin.len hot;
  scores = Vector.Lin.map (fn r -> r.key + r.val * 2) hot2;
  (total, s2) = Vector.Lin.fold plus 0 scores;
  u = print "kept {n}, total {total}";
  Vector.Lin.free s2.
