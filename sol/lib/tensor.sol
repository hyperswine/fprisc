# Dense linear tensors. Shape [] is one scalar. A zero extent gives no cells.
# Transpose permutes strides, reshape copies only a non-contiguous view.
# Public operations consume their arguments, including toList and zipWith.
ML = use "ml".
Tensor 1 a = Type (Dense (List Int) (List Int) (Vector 1 a)).

extent n d = if d < 0 then error "tensor: negative dimension" else n * d.
size ds = List.fold extent 1 ds.
strideStep state d = (n, ss) = state; (extent n d, n :: ss).
strides ds = (n, ss) = List.fold strideStep (1, []) (List.rev ds); ss.
check ok why = if ok then Unit else error "tensor: {why}".
fromList ds xs =
  _ = check (size ds == List.len xs) "wrong number of cells";
  Dense ds (strides ds) (Vector.Lin.fromList xs).
shape t = Dense ds ss v = t; (ds, Dense ds ss v).
free t = Dense ds ss v = t; Vector.Lin.free v.
mapCells f t = Dense ds ss v = t; Dense ds ss (Vector.Lin.map f v).

# Layout for a row-major output index mapped to a strided input.
advance state pair =
  (i, off) = state;
  (d, s) = pair;
  (i / d, off + (i % d) * s).
offset layout i = (left, off) = List.fold advance (i, 0) layout; off.
layout ds ss = List.rev (List.zip ds ss).
copyCells : (n : Int | measure n) -> Int -> List (Int, Int) -> Vector 1 a -> Vector 1 a -> Vector 1 a .
copyCells n i l v out | n <= 0 = _ = Vector.Lin.free v; out.
copyCells n i l v out =
  (x, v2) = Vector.Lin.get (offset l i) v;
  copyCells (n - 1) (i + 1) l v2 (Vector.Lin.push x out).
contiguous ds ss v =
  if ss == strides ds then v else copyCells (size ds) 0 (layout ds ss) v (Vector.Lin.new Unit).
toList t = Dense ds ss v = t; Vector.Lin.toList (contiguous ds ss v).
reshape dims t =
  Dense ds ss v = t;
  _ = check (size dims == size ds) "reshape changes cell count";
  Dense dims (strides dims) (contiguous ds ss v).
axisOk ds i = check (i >= 0 and i < List.len ds) "axis out of range".
swap i j xs =
  List.map (fn k -> xs ! (if k == i then j else if k == j then i else k)) (List.range 0 (List.len xs - 1)).
transpose i j t =
  Dense ds ss v = t;
  _ = axisOk ds i;
  _ = axisOk ds j;
  Dense (swap i j ds) (swap i j ss) v.

# Align trailing axes. A unit dimension can expand to zero.
pad n xs = List.fold (fn acc x -> 1 :: acc) xs (List.range 1 n).
align n xs = if n <= List.len xs then xs else pad (n - List.len xs) xs.
mergeDim pair =
  (a, b) = pair;
  if a == 1 then b else if b == 1 or a == b then a else error "tensor: incompatible dimensions".
broadcast xs ys = List.map mergeDim (List.zip (align (List.len ys) xs) (align (List.len xs) ys)).
expand ds ss target =
  n = List.len target;
  List.map (fn pair -> (d, s) = pair; if d == 1 then 0 else s) (List.zip (align n ds) (align n ss)).
zipCells : (n : Int | measure n) -> Int -> (a -> b -> c) -> List (Int, Int) -> List (Int, Int) -> Vector 1 a -> Vector 1 b -> Vector 1 c -> Vector 1 c .
zipCells n i f la lb a b out | n <= 0 =
  _ = Vector.Lin.free a; _ = Vector.Lin.free b; out.
zipCells n i f la lb a b out =
  (x, a2) = Vector.Lin.get (offset la i) a;
  (y, b2) = Vector.Lin.get (offset lb i) b;
  zipCells (n - 1) (i + 1) f la lb a2 b2 (Vector.Lin.push (f x y) out).
zipCellsWith f lhs rhs =
  Dense da sa a = lhs;
  Dense db sb b = rhs;
  ds = broadcast da db;
  la = layout ds (expand da sa ds);
  lb = layout ds (expand db sb ds);
  Dense ds (strides ds) (zipCells (size ds) 0 f la lb a b (Vector.Lin.new Unit)).

without i xs = List.take i xs + List.drop (i + 1) xs.
reduceLine : (n : Int | measure n) -> Int -> Int -> (b -> a -> b) -> b -> Vector 1 a -> (b, Vector 1 a) .
reduceLine n k s f acc v | n <= 0 = (acc, v).
reduceLine n k s f acc v =
  (x, v2) = Vector.Lin.get k v;
  reduceLine (n - 1) (k + s) s f (f acc x) v2.
reduceCells : (n : Int | measure n) -> Int -> List (Int, Int) -> Int -> Int -> (b -> a -> b) -> b -> Vector 1 a -> Vector 1 b -> Vector 1 b .
reduceCells n i l d s f z v out | n <= 0 = _ = Vector.Lin.free v; out.
reduceCells n i l d s f z v out =
  (x, v2) = reduceLine d (offset l i) s f z v;
  reduceCells (n - 1) (i + 1) l d s f z v2 (Vector.Lin.push x out).
reduce axis f z t =
  Dense ds ss v = t;
  _ = axisOk ds axis;
  dims = without axis ds;
  l = layout dims (without axis ss);
  Dense dims (strides dims) (reduceCells (size dims) 0 l (ds ! axis) (ss ! axis) f z v (Vector.Lin.new Unit)).

# Broadcast only the leading batch axes. Gather a strided matrix per
# operand, then reuse the exact/F64 native mmul path for each product.
gather : (n : Int | measure n) -> Int -> Int -> List (Int, Int) -> Vector 1 a -> Vector 1 a -> (Vector 1 a, Vector 1 a) .
gather n i start l v out | n <= 0 = (out, v).
gather n i start l v out =
  (x, v2) = Vector.Lin.get (start + offset l i) v;
  gather (n - 1) (i + 1) start l v2 (Vector.Lin.push x out).
splitMatrix ds ss =
  rank = List.len ds;
  _ = check (rank >= 2) "matmul needs at least two axes";
  p = rank - 2;
  (List.take p ds, List.take p ss, layout (List.drop p ds) (List.drop p ss), ds ! p, ds ! (p + 1)).
BatchPlan = Type (Plan (List (Int, Int)) (List (Int, Int)) (List (Int, Int)) (List (Int, Int)) Int Int Int).
batch : (n : Int | measure n) -> Int -> BatchPlan -> Vector 1 a -> Vector 1 a -> Vector 1 a -> Vector 1 a .
batch n i plan a b out | n <= 0 = _ = Vector.Lin.free a; _ = Vector.Lin.free b; out.
batch n i plan a b out =
  Plan ba bb la lb r k c = plan;
  (ma, a2) = gather (r * k) 0 (offset ba i) la a (Vector.Lin.new Unit);
  (mb, b2) = gather (k * c) 0 (offset bb i) lb b (Vector.Lin.new Unit);
  (mc, ma2, mb2) = Vector.Lin.mmul r k c ma mb;
  _ = Vector.Lin.free ma2;
  _ = Vector.Lin.free mb2;
  out2 = List.fold (fn v x -> Vector.Lin.push x v) out (Vector.Lin.toList mc);
  batch (n - 1) (i + 1) plan a2 b2 out2.
matmul lhs rhs =
  Dense da sa a = lhs;
  Dense db sb b = rhs;
  (pa, qa, la, r, k) = splitMatrix da sa;
  (pb, qb, lb, k2, c) = splitMatrix db sb;
  _ = check (k == k2) "matmul inner dimensions differ";
  outer = broadcast pa pb;
  dims = outer + [r,c];
  plan = Plan (layout outer (expand pa qa outer)) (layout outer (expand pb qb outer)) la lb r k c;
  Dense dims (strides dims) (batch (size outer) 0 plan a b (Vector.Lin.new Unit)).

addF64 : F64 -> F64 -> F64 .
addF64 x y = x + y.
mulF64 : F64 -> F64 -> F64 .
mulF64 x y = x * y.

# Cross the ownership boundary explicitly. Materialize a strided view once.
packF32 t =
  (ds,t2) = shape t;
  ML.fromList ds (toList t2).
unpackF32 packed = fromList (ML.shape packed) (ML.toList packed).

T = Struct {
  packF32 = fn t -> packF32 t,
  unpackF32 = fn t -> unpackF32 t,
  addF64 = fn a b -> zipCellsWith addF64 a b,
  mulF64 = fn a b -> zipCellsWith mulF64 a b,
  sumF64 = fn axis t -> reduce axis addF64 0.0 t,
  matmul = fn a b -> matmul a b,
  fromList = fn dims xs -> fromList dims xs,
  shape = fn t -> shape t,
  free = fn t -> free t,
  toList = fn t -> toList t,
  map = fn f t -> mapCells f t,
  transpose = fn i j t -> transpose i j t,
  reshape = fn dims t -> reshape dims t,
  zipWith = fn f a b -> zipCellsWith f a b,
  add = fn a b -> zipCellsWith (fn x y -> x + y) a b,
  mul = fn a b -> zipCellsWith (fn x y -> x * y) a b,
  reduce = fn axis f z t -> reduce axis f z t,
  sum = fn axis t -> reduce axis (fn a b -> a + b) 0 t
}.
