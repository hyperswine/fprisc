# Run with SOL_METAL_MAP=metal on Apple Silicon to exercise device guards.
divide : Int -> Int -> Int .
divide d x = x / d.
square : Int -> Int .
square x = x * x - 1.
branch : Int -> Int .
branch x = if x < 0 then 0 else x.
wide : Int -> Int .
wide x = x + 2147483648.
check f xs =
  got = Vector.Lin.toList (Vector.Lin.map f (Vector.Lin.fromList xs));
  if got == List.map f xs then Unit else error "incorrect integer map".
> xs = List.range (0 - 513) 519;
  check (divide 7) xs >>
  check (divide (0 - 3)) xs >>
  check (divide 1) (List.range 2147483500 2147483647) >>
  check (divide (0 - 1)) (List.range (0 - 2147483648) (0 - 2147483500)) >>
  check (divide 3) (List.range 2147483600 2147483800) >>
  check (divide 2147483648) xs >>
  check square (List.range 46290 46500) >>
  check branch xs >>
  check wide xs >>
  print "metal-map: PASS".
