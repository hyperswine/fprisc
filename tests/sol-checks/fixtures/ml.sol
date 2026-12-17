M = use "../../../sol/lib/ml".
L = use "../../../sol/lib/tensor".
assert ok label = if ok then Unit else error "ml: {label}".
near x y = x - y < 0.00001f and y - x < 0.00001f.
same xs ys = List.len xs == List.len ys and List.all (fn p -> (a,b) = p; near a b) (List.zip xs ys).
# The sum check fails by about 8% with a single float accumulator.
probe : F32 -> F32 .
probe x = (x + 1f) - x.
> xs = List.map (fn i -> F32.ofInt (16777216 + i * 4)) (List.range 0 4096);
  ys = Vector.Lin.toList (Vector.Lin.map probe (Vector.Lin.fromList xs));
  _ = assert (ys ! 2000 == 0f and probe 16777216f == 0f) "F32 intermediate";
  _ = assert ((16777216.0 + 1.0) - 16777216.0 == 1.0) "F64 changed";
  _ = assert (M.bits (M.bfloat 1.00390625f) == 16256) "even tie";
  _ = assert (M.bits (M.bfloat 1.01171875f) == 16258) "odd tie";
  _ = assert (M.widen (M.bfloat -2.5f) == -2.5f) "negative BF16";
  a = M.fromList [2,3] [1f,2f,3f,4f,5f,6f];
  b = M.transpose a;
  _ = assert (M.bytes a == 24 and M.lowBytes (M.toBF16 a) == 12) "storage";
  _ = assert (same (M.toList (M.matmul a b)) [14f,32f,32f,77f]) "matmul";
  _ = assert (same (M.toList (M.mixed (M.toBF16 a) (M.toBF16 b))) [14f,32f,32f,77f]) "mixed";
  _ = assert (same (M.toList (M.dense b (M.vector [1f,2f]) a)) [15f,34f,33f,79f]) "bias";
  _ = assert (same (M.toList (M.rowSums a)) [6f,15f] and same (M.toList (M.columnSums a)) [5f,7f,9f]) "reductions";
  _ = assert (M.sum (M.matmul (M.fill [2,0] 1f) (M.fill [0,3] 1f)) == 0f) "zero inner";
  big = M.sum (M.fill [4000000] 0.1f);
  _ = assert (big > 399996f and big < 400004f) "sum precision";
  _ = assert (same (M.toList (M.relu (M.vector [-2f,3f]))) [0f,3f]) "relu";
  z = M.fromList [1,2] [10000f,10000f];
  y = M.fromList [1,2] [0f,1f];
  _ = assert (near (M.crossEntropy z y) 0.6931472f) "logsumexp";
  _ = assert (same (M.toList (M.crossEntropyGrad z y)) [0.5f,-0.5f]) "gradient";
  _ = assert (M.mse y (M.sgd 1f z z) == 0.5f) "sgd";
  (w,opt) = M.adam 0.1f y y (M.adamInit y);
  _ = assert (near (M.sum w) 0.9f) "adam";
  t = L.transpose 0 1 (L.fromList [2,3] [1f,2f,3f,4f,5f,6f]);
  _ = assert (same (L.toList (L.unpackF32 (L.packF32 t))) (M.toList b)) "strides";
  print "ml PASS".
