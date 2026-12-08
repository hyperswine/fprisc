# Packed ARGB tint. Timed calls include CPU packing and GPU completion.
unsafe program.
L = use "std/list".
channel a b w = (a * (255 - w) + b * w + 127) / 255.
reference rgb w p =
  ch = fn place -> channel ((p / place) % 256) ((rgb / place) % 256) w * place;
  (p / 16777216) * 16777216 + ch 65536 + ch 256 + ch 1.
verify weight =
  xs = [0,4294967295,4278190080,2130706433,16909060,4294901760,65280,255];
  expected = L.map (reference 6491253 weight) xs;
  vs = Vector.Lin.toList (Pixel.tint 6491253 weight (Vector.Lin.fromList xs));
  if vs == expected then Unit else error "pixel mismatch".
trial n =
  input = Vector.Lin.range 0 (n - 1);
  t = Sys.mtime Unit;
  out = Pixel.tint 6491253 127 input;
  elapsed = Sys.mtime Unit - t;
  (final, consumed) = Vector.Lin.get (n - 1) out;
  _ = Vector.Lin.free consumed;
  if final == reference 6491253 127 (n - 1) then print "{n} {elapsed}" else error "last pixel mismatch".
pack (r :: g :: b :: a :: rest) = (a * 16777216 + r * 65536 + g * 256 + b) :: pack rest.
pack Nil = Nil.
pack bad = error "incomplete RGBA pixel".
imageTrial path =
  xs = pack (Bytes.toList (unwrap (readBytes path)));
  v = Vector.Lin.fromList xs;
  t = Sys.mtime Unit;
  out = Pixel.tint 6491253 127 v;
  elapsed = Sys.mtime Unit - t;
  if Vector.Lin.toList out == L.map (reference 6491253 127) xs then print "verified {L.length xs} art pixels, {elapsed} ticks"
  else error "art pixel mismatch".
main =
  _ = verify 0;
  _ = verify 1;
  _ = verify 127;
  _ = verify 254;
  _ = verify 255;
  _ = if Vector.Lin.toList (Pixel.tint 0 0 (Vector.Lin.fromList [])) == [] then Unit else error "empty pixels";
  _ = L.map imageTrial (args Unit);
  _ = L.map trial [5152,329728,1048576,4194304,5152,329728,1048576,4194304,5152,329728,1048576,4194304];
  Unit.
