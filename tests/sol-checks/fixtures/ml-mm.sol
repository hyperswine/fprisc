# Digest of one CPU product big enough for three threads, with ragged row
# shares and vector remainders. ml.sol compares kernels and thread counts.
M = use "../../../sol/lib/ml".
draw state i =
  (s,xs) = state;
  next = (s * 48271) % 2147483647;
  (next,(F32.ofInt next / 1073741824f - 1f) :: xs).
values seed count =
  (last,xs) = List.fold draw (seed,[]) (List.range 1 count);
  xs.
> a = M.fromList [97,509] (values 1777 (97 * 509));
  b = M.fromList [509,523] (values 3821 (509 * 523));
  print (Hex.encode (Sha256.bytes (Packed.floats (M.toList (M.matmul a b))))).
