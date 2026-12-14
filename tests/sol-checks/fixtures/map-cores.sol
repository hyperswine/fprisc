# Compare all rows, including uneven chunk boundaries, with interpreter results.
affine : Int -> Int .
affine x = 3 * x - 7.
scale : Int -> Int -> Int .
scale a x = (x * a - 13) / 7.
fraction : Int -> F64 .
fraction x = Num.div x 8.
wide : Int -> Int .
wide x = x + 9223372036854775807.
divide : Int -> Int .
divide x = 9 / (x - 300).
check ok = if ok then Unit else error "map-cores mismatch".
> xs = List.range 0 1032;
  a = List.map affine xs;
  b = Vector.Lin.toList (Vector.Lin.map affine (Vector.Lin.fromList xs));
  c = Vector.Lin.toList (Vector.Lin.map (scale 5) (Vector.Lin.fromList xs));
  d = Vector.Lin.toList (Vector.Lin.map fraction (Vector.Lin.fromList xs));
  e = List.map wide xs;
  _ = check (a == b and c == List.map (scale 5) xs);
  if args Unit == ["zero"] then print (List.map divide xs) else print (a,c,List.map F64.str d,e).
