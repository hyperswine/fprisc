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
  assert (ys ! 2000 == 0f and probe 16777216f == 0f) "F32 intermediate";
  assert ((16777216.0 + 1.0) - 16777216.0 == 1.0) "F64 changed";
  assert (M.bits (M.bfloat 1.00390625f) == 16256) "even tie";
  assert (M.bits (M.bfloat 1.01171875f) == 16258) "odd tie";
  assert (M.widen (M.bfloat -2.5f) == -2.5f) "negative BF16";
  a = M.fromList [2,3] [1f,2f,3f,4f,5f,6f];
  b = M.transpose a;
  assert (M.bytes a == 24 and M.lowBytes (M.toBF16 a) == 12) "storage";
  assert (same (M.toList (M.matmul a b)) [14f,32f,32f,77f]) "matmul";
  assert (same (M.toList (M.mixed (M.toBF16 a) (M.toBF16 b))) [14f,32f,32f,77f]) "mixed";
  assert (same (M.toList (M.dense b (M.vector [1f,2f]) a)) [15f,34f,33f,79f]) "bias";
  assert (same (M.toList (M.rowSums a)) [6f,15f] and same (M.toList (M.columnSums a)) [5f,7f,9f]) "reductions";
  assert (M.sum (M.matmul (M.fill [2,0] 1f) (M.fill [0,3] 1f)) == 0f) "zero inner";
  big = M.sum (M.fill [4000000] 0.1f);
  assert (big > 399996f and big < 400004f) "sum precision";
  assert (same (M.toList (M.relu (M.vector [-2f,3f]))) [0f,3f]) "relu";
  z = M.fromList [1,2] [10000f,10000f];
  y = M.fromList [1,2] [0f,1f];
  assert (near (M.crossEntropy z y) 0.6931472f) "logsumexp";
  assert (same (M.toList (M.crossEntropyGrad z y)) [0.5f,-0.5f]) "gradient";
  assert (M.mse y (M.sgd 1f z z) == 0.5f) "sgd";
  (w,opt) = M.adam 0.1f y y (M.adamInit y);
  # A 2x3 input, 2 hidden units and one output. Exercise same-size
  # parameter replacement and repeated reuse on the device.
  bias1 = M.vector [-20f,-30f];
  bias2 = M.vector [1f];
  v = M.fromList [2,1] [2f,-1f];
  infer = fn weights -> M.mlp 1 b bias1 weights bias2 a;
  assert (same (M.toList (infer v)) [-1f,-22f]) "resident relu";
  assert (same (M.toList (infer v)) [-1f,-22f]) "resident reuse";
  assert (same (M.toList (infer (M.fill [2,1] 1f))) [3f,60f]) "changed weights";
  assert (same (M.toList (M.mlp 1 b bias1 v (M.vector [2f]) a)) [0f,-21f]) "changed bias";
  hid = M.denseAct 2 b bias1 a;
  assert (same (M.toList hid) (M.toList (M.tanh (M.bias (M.matmul a b) bias1)))) "fused tanh";
  assert (same (M.toList (M.mlp 2 b bias1 v bias2 a)) (M.toList (M.dense v bias2 hid))) "resident tanh";
  assert (same (M.toList (M.denseAct 1 (M.fill [0,2] 0f) (M.vector [-1f,3f]) (M.fill [1,0] 0f))) [0f,3f]) "empty inner";
  assert (near (M.sum w) 0.9f) "adam";
  assert (same (M.toList (M.transposeMatmul b b)) [14f,32f,32f,77f] and same (M.toList (M.matmulTranspose a a)) [14f,32f,32f,77f]) "transposed products";
  assert (same (M.toList (M.columnSums (M.fill [0,3] 1f))) [0f,0f,0f]) "empty column sums";
  ink = unwrap (Bytes.fromList [0,1,127,128,255,7]);
  assert (same (M.toList (M.fromBytes [2,3] ink)) [0f,1f,127f,128f,255f,7f]) "bytes";
  assert (M.sum (M.fromBytes [3] (unwrap (Bytes.slice 3 3 ink))) == 390f and M.bytes (M.fromBytes [0] (Bytes.empty Unit)) == 0) "sliced and empty bytes";
  t = L.transpose 0 1 (L.fromList [2,3] [1f,2f,3f,4f,5f,6f]);
  assert (same (L.toList (L.unpackF32 (L.packF32 t))) (M.toList b)) "strides" >>
  print "ml PASS".
