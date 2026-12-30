# Immutable row-major tensors. Rank one is a packed vector. Shape [] is
# one scalar. The separate types keep reductions and optimizer state in F32.
BF16 = Type (BFloat Int).
Tensor = Type (Dense (List Int) Bytes).
Low = Type (Reduced (List Int) Bytes).

check ok why = if ok then Unit else error "ml: {why}".
extent n d = if d < 0 then error "ml: negative dimension" else n * d.
size ds = List.fold extent 1 ds.
matrix [m,n] = (m,n).
matrix _ = error "ml: expected a matrix".
bfloat x = BFloat (Packed.bfloat x).
bits (BFloat u) = u.
widen (BFloat u) = Packed.widen u.

fromList ds xs =
  _ = check (size ds == List.len xs) "wrong cell count";
  Dense ds (Packed.floats xs).
# One cell per byte, each a whole number from 0f to 255f: pixels and samples
# straight from a file, without a list in between.
fromBytes ds x =
  _ = check (size ds == Bytes.len x) "wrong cell count";
  Dense ds (Packed.bytes x).
fill ds x = Dense ds (Packed.fill (size ds) x).
vector xs = fromList [List.len xs] xs.
shape (Dense ds _) = ds.
bytes (Dense _ x) = Bytes.len x.
lowBytes (Reduced _ x) = Bytes.len x.
toList (Dense _ x) = Packed.values x.
reshape dims (Dense ds x) =
  _ = check (size dims == size ds) "reshape changes cell count";
  Dense dims x.
toBF16 (Dense ds x) = Reduced ds (Packed.pack x).
toF32 (Reduced ds x) = Dense ds (Packed.unpack x).

unary op alpha (Dense ds x) = Dense ds (Packed.unary op alpha x).
binary op (Dense ds x) (Dense es y) =
  _ = check (ds == es) "shapes differ";
  Dense ds (Packed.binary op x y).
add a b = binary 0 a b.
sub a b = binary 1 a b.
mul a b = binary 2 a b.
divide a b = binary 3 a b.
reluBackward pre grad = binary 4 pre grad.
scale alpha x = unary 0 alpha x.
relu x = unary 1 0f x.
sqrtCells x = unary 2 0f x.
shift alpha x = unary 3 alpha x.
sigmoid x = unary 4 0f x.
tanh x = unary 5 0f x.
sum (Dense _ x) = Packed.sum x.
mean x =
  n = size (shape x);
  _ = check (n > 0) "empty mean";
  sum x / F32.ofInt n.

matmul (Dense da a) (Dense db b) =
  (m,k) = matrix da;
  (l,n) = matrix db;
  _ = check (k == l) "matmul inner dimensions differ";
  Dense [m,n] (Packed.mm m k n a b).
bias (Dense ds x) (Dense bs b) =
  (m,n) = matrix ds;
  _ = check (bs == [n]) "expected one bias per output";
  Dense ds (Packed.bias m n x b).
# One dense layer or two with a resident hidden tensor. Activation codes
# are 0 for identity, 1 for ReLU and 2 for tanh. The output layer is linear.
denseAct op (Dense dw w) (Dense db b) (Dense dx x) =
  (m,k) = matrix dx;
  (l,h) = matrix dw;
  _ = check (l == k and db == [h]) "dense shape mismatch";
  _ = check (op >= 0 and op <= 2) "invalid activation";
  if h == 0 then Dense [m,0] (Packed.fill 0 0f)
  else Dense [m,h] (Packed.dense m k h 0 op x w b (Packed.fill 0 0f) (Packed.fill 0 0f)).
dense weights offsets x = denseAct 0 weights offsets x.
mlp op (Dense dw w) (Dense db b) (Dense dv v) (Dense dc c) (Dense dx x) =
  (m,k) = matrix dx;
  (l,h) = matrix dw;
  (r,n) = matrix dv;
  _ = check (l == k and r == h and db == [h] and dc == [n]) "mlp shape mismatch";
  _ = check (op >= 0 and op <= 2 and h > 0 and n > 0) "invalid activation or layer width";
  Dense [m,n] (Packed.dense m k h n op x w b v c).
mixed a b = matmul (toF32 a) (toF32 b).
transpose (Dense ds x) =
  (m,n) = matrix ds;
  Dense [n,m] (Packed.rows 1 m n x).
rowSums (Dense ds x) =
  (m,n) = matrix ds;
  Dense [m] (Packed.rows 0 m n x).
columnSums (Dense ds x) =
  (m,n) = matrix ds;
  Dense [n] (Packed.rows 4 m n x).
# Products with one operand transposed, without building the transpose.
transposeMatmul (Dense da a) (Dense db b) =
  (k,m) = matrix da;
  (l,n) = matrix db;
  _ = check (k == l) "matmul inner dimensions differ";
  Dense [m,n] (Packed.mmt 1 m k n a b).
matmulTranspose (Dense da a) (Dense db b) =
  (m,k) = matrix da;
  (n,l) = matrix db;
  _ = check (k == l) "matmul inner dimensions differ";
  Dense [m,n] (Packed.mmt 2 m k n a b).
normalize op (Dense ds x) =
  (m,n) = matrix ds;
  _ = check (n > 0) "empty class axis";
  Dense ds (Packed.rows op m n x).
softmax x = normalize 2 x.
logSoftmax x = normalize 3 x.
mse predicted target =
  d = sub predicted target;
  mean (mul d d).
# Each target row is a probability distribution over classes.
crossEntropy logits targets =
  losses = rowSums (mul targets (logSoftmax logits));
  0f - mean losses.
crossEntropyGrad logits targets =
  (m,n) = matrix (shape logits);
  _ = check (m > 0) "empty batch";
  scale (1f / F32.ofInt m) (sub (softmax logits) targets).

sgd rate weights grad = sub weights (scale rate grad).
# Powers stay with their moments, so independent layers can step separately.
Adam = Type (Moments Tensor Tensor F32 F32).
adamInit weights =
  zero = fill (shape weights) 0f;
  Moments zero zero 1f 1f.
# One packed pass returns the new weights and both moments, joined.
adam rate (Dense ds w) (Dense gs g) (Moments (Dense ms m) (Dense vs v) p q) =
  _ = check (ds == gs and ds == ms and ds == vs) "shapes differ";
  p2 = p * 0.9f;
  q2 = q * 0.999f;
  cells = 4 * size ds;
  out = Packed.adam rate (1f / (1f - p2)) (1f / (1f - q2)) w g m v;
  part = fn i -> Dense ds (unwrap (Bytes.slice (i * cells) cells out));
  (part 0, Moments (part 1) (part 2) p2 q2).

# Full-batch MSE with fresh Adam state. The reference path reuses the
# ordinary packed operations. Differentiate the hidden layer before either
# layer's update. A ReLU output is positive exactly when its input was.
adamLayer w b = (w,b,adamInit w,adamInit b).
adamStep rate (w,b,wm,bm) x d =
  (w2,wm2) = adam rate w (transposeMatmul x d) wm;
  (b2,bm2) = adam rate b (columnSums d) bm;
  (w2,b2,wm2,bm2).
trainReference op steps rate x y w b v c =
  count = F32.ofInt (size (shape y));
  step = fn state i ->
    (first,last) = state;
    (fw,fb,fm,bm) = first;
    (lw,lb,lm,cm) = last;
    a = denseAct op fw fb x;
    d = scale (2f / count) (sub (dense lw lb a) y);
    back = matmulTranspose d lw;
    dz = if op == 1 then reluBackward a back
         else mul back (shift 1f (scale (-1f) (mul a a)));
    (fw2,fm2) = adam rate fw (transposeMatmul x dz) fm;
    (fb2,bm2) = adam rate fb (columnSums dz) bm;
    ((fw2,fb2,fm2,bm2),adamStep rate last a d);
  init = (adamLayer w b,adamLayer v c);
  ((w2,b2,_,_),(v2,c2,_,_)) = List.fold step init (List.range 1 steps);
  (w2,b2,v2,c2).

# Parameters are returned as four immutable tensors from one readback.
trainAdam op steps rate x y w b v c =
  Dense dx xs = x;
  Dense dy ys = y;
  Dense dw ws = w;
  Dense db bs = b;
  Dense dv vs = v;
  Dense dc cs = c;
  (m,k) = matrix dx;
  (l,h) = matrix dw;
  (r,n) = matrix dv;
  _ = check (l == k and r == h and dy == [m,n] and db == [h] and dc == [n]) "training shape mismatch";
  _ = check (steps > 0 and rate > 0f and (op == 1 or op == 2)) "invalid training options";
  result = Packed.trainAdam m k h n op steps rate xs ys ws bs vs cs;
  if Bytes.len result == 0 then trainReference op steps rate x y w b v c
  else
    take = fn ds offset -> Dense ds (unwrap (Bytes.slice (4 * offset) (4 * size ds) result));
    start = (k + 1) * h;
    (take dw 0,take db (k * h),take dv start,take dc (start + h * n)).
