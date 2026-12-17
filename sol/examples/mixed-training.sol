# Two-class classifier with BF16 forward operands and FP32 gradients.
M = use "../lib/ml".
x = M.fromList [4,2] [1f,0f,0f,1f,2f,1f,1f,2f].
y = M.fromList [4,2] [1f,0f,0f,1f,1f,0f,0f,1f].
inputs = M.toBF16 x.
logits w = M.mixed inputs (M.toBF16 w).
loss w = M.crossEntropy (logits w) y.
step state i =
  (w,opt) = state;
  d = M.crossEntropyGrad (logits w) y;
  grad = M.matmul (M.transpose x) d;
  M.adam 0.1f w grad opt.
> w = M.fromList [2,2] [0f,0f,0f,0f];
  (trained,opt) = List.fold step (w,M.adamInit w) (List.range 1 40);
  _ = print (F32.str (loss w));
  after = loss trained;
  if after < 0.02f then print (F32.str after) else error "classifier failed to converge".
