# mandel.sol — Mandelbrot in F64. Coordinates are floats, escape counts Ints.
# (The former Q16.16 version is gone: no fix library, no manual scaling.)
#
# JIT note: the typed tier compiles the per-pixel map natively — the
# complex-square recursion runs on f64 state, with the plane constants folded
# in as f64 CAFs — and the all-int escape counts take the i64 fold unchanged.

# z(n+1) = (zr(n)^2 - zi(n)^2 + cr, 2*zr(n)*zi(n) + ci)
# c is the complex plane point (cr, ci) corresponding to the pixel; z(0) = 0.

w = 96.
h = 36.
maxIter = 80.

xmin = 0.0 - 2.213.  # -2.213 .. 0.787
xspan = 3.0.
ymin = 0.0 - 1.2.    # -1.2 .. 1.2
yspan = 2.4.

dx = xspan / F64.ofInt w.
dy = yspan / F64.ofInt h.

mand : F64 -> F64 -> F64 -> F64 -> (k : Int | measure k) -> Int .
mand cr ci zr zi k | k <= 0 = 0.
mand cr ci zr zi k =
  r2 = zr * zr;
  i2 = zi * zi;
  case r2 + i2 > 4.0 of
    True -> k
  | False -> mand cr ci (r2 - i2 + cr) (2.0 * zr * zi + ci) (k - 1).

pix : Int -> Int .
pix i =
  col = (i - 1) % w;
  row = (i - 1) / w;
  mand (xmin + F64.ofInt col * dx) (ymin + F64.ofInt row * dy) 0.0 0.0 maxIter.

plus a b = a + b.

palette = ["@", "#", "*", "+", "=", "-", ":", ".", " "].
# The palette is indexed by the escape count divided by 10, with 0 mapping to "@"
charFor c = case c == 0 of
  True -> "@"
| False -> palette ! (case c / 10 > 8 of True -> 8 | False -> c / 10).

rowStr cs = cs |> List.map charFor |> String.join "".

# row r (0-based) of the row-major counts
rowOf : List Int -> (r : Int | r >= 0) -> String .
rowOf cs r = cs |> List.drop (r * w) |> List.take w |> rowStr.

# pix maps 1..(w*h) to the escape count for each pixel. The counts are collected
# into a Vec, folded to compute the checksum, and printed row by row.
> v = Vector.Lin.fromList (List.range 1 (w * h));
  counts = Vector.Lin.map pix v;
  (checksum, c2) = Vector.Lin.fold plus 0 counts;
  cl = Vector.Lin.toList c2;
  u = print (List.range 0 (h - 1) |> List.map (rowOf cl) |> String.join (String.fromCode 10));
  print "checksum: {checksum} ({w}x{h}, {maxIter} iters)".
