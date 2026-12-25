# matrix.sol — a 2D Numeric matrix over the linear SoA Vector, plus CSV in
# and out. Row-major cells live in ONE Vec column, so elementwise maps go
# through Vector.map and hit the typed JIT tier; indexed work (matmul,
# row/col selection) threads the Vec through get/set the same way the
# Prolog engine threads its heap.
#
#   Matrix a = Type 1 (Mat Int Int (Vector a))   (elements of any type: Int from a CSV, F64 for a net)
#
# The wrapper is LINEAR and the Vector field is DECLARED (not a bare type
# var), so the checker tracks the payload: dropping a matrix, using one
# twice, or leaking the Vec out of a destructure is a compile error.
# Interrogations thread — (x, Matrix) back, same shape as Vector.len.
#
#   mx = use "../lib/matrix". M = mx.M.
#
# Values are Numeric: integer CSVs stay exact bignums; inexactness enters
# only through Numeric.div (M.colMeans), whose result is F64.
#
# Style per 2026-09-01-STYLE.md: the work lives in top-level clause functions (case
# arms are expressions, so anything needing binds is a clause with
# guards); the Struct is the thin public surface.

base = use "base".

Matrix a = Type 1 (Mat Int Int (Vector 1 a)).
# `xs == []` would compare a list of floats, which == does not reach
mNil xs = case xs of [] -> True | _ -> False.

# ---- construction ----------------------------------------------------------

mFromRows rss = case rss of
    [] -> Mat 0 0 (Vector.Lin.new Unit)
  | r0 :: _ -> c = List.len r0; Mat (List.len rss) c (Vector.Lin.fromList (mFlatten c rss)).

# ragged input is the caller's bug: the first row's width is the contract,
# and a mismatch panics rather than silently mis-indexing every later cell
mFlatten : Int -> (rss : List (List a) | measure rss) -> List a .
mFlatten c rss = case rss of
    [] -> []
  | r :: rest -> (if List.len r != c then error "matrix: ragged row ({List.len r} fields vs {c})"
      else r + (mFlatten c rest)).

mRep : (n : Int | measure n) -> a -> List a .
mRep n x | n <= 0 = [].
mRep n x = x :: mRep (n - 1) x.

# 0 .. n-1: row/column indices are 0-based
mIota n = mIotaFrom 0 n.
mIotaFrom : (i : Int | measure (n - i)) -> (n : Int) -> List Int .
mIotaFrom i n | i >= n = [].
mIotaFrom i n = i :: mIotaFrom (i + 1) n.

# ---- interrogation (threads, like Vector.len) ---------------------------------

mDims m = Mat r c v = m; (r, c, Mat r c v).

mGet i j m =
  Mat r c v = m;
  (x, v2) = Vector.Lin.get (i * c + j) v;
  (x, Mat r c v2).

mSet i j x m =
  Mat r c v = m;
  Mat r c (Vector.Lin.set (i * c + j) x v).

# n cells starting at k, striding s (shared by row and col)
mGather : Int -> Int -> (n : Int | measure n) -> Vector 1 a -> (List a, Vector 1 a) .
mGather k s n v | n <= 0 = ([], v).
mGather k s n v =
  (x, v2) = Vector.Lin.get k v;
  (xs, v3) = mGather (k + s) s (n - 1) v2;
  (x :: xs, v3).

mRow i m =
  Mat r c v = m;
  (xs, v2) = mGather (i * c) 1 c v;
  (xs, Mat r c v2).

mCol j m =
  Mat r c v = m;
  (xs, v2) = mGather j c r v;
  (xs, Mat r c v2).

# rows by 0-based index, in the order given, as lists
mRowsAt : (is : List Int | measure is) -> Matrix a -> (List (List a), Matrix a) .
mRowsAt is m = case is of
    [] -> ([], m)
  | i :: rest ->
  (xs, m2) = mRow i m;
  (rss, m3) = mRowsAt rest m2;
  (xs :: rss, m3).

mAllRows m = (r, c, m2) = mDims m; mRowsAt (mIota r) m2.

# ---- selection (new matrix out, source threads back) -----------------------

mSelectRows is m = (rss, m2) = mRowsAt is m; (mFromRows rss, m2).

mHead n m =
  (r, c, m2) = mDims m;
  mSelectRows (mIota (Numeric.min n r)) m2.

mPicks : (js : List Int | measure js) -> List a -> List a .
mPicks js xs = case js of [] -> [] | j :: rest -> xs ! j :: mPicks rest xs.

mSelectCols js m =
  (rss, m2) = mAllRows m;
  (mFromRows (map (fn xs -> mPicks js xs) rss), m2).

# ---- maps ------------------------------------------------------------------

# elementwise: ONE Vector.map over the cells column — this is the JIT path
mMap f m = Mat r c v = m; Mat r c (Vector.Lin.map f v).

mOverStride : Int -> Int -> (n : Int | measure n) -> (a -> a) -> Vector 1 a -> Vector 1 a .
mOverStride k s n f v | n <= 0 = v.
mOverStride k s n f v =
  (x, v2) = Vector.Lin.get k v;
  mOverStride (k + s) s (n - 1) f (Vector.Lin.set k (f x) v2).

mMapRow i f m = Mat r c v = m; Mat r c (mOverStride (i * c) 1 c f v).
mMapCol j f m = Mat r c v = m; Mat r c (mOverStride j c r f v).

# every row-as-list to a value: [f (row 0), ..., f (row r-1)]
mMapRows f m = (rss, m2) = mAllRows m; (map f rss, m2).

# ---- algebra ---------------------------------------------------------------

# unequal lengths are the caller's bug, named rather than a failed binding
mDot : (xs : List Int | measure xs) -> List Int -> Int .
mDot xs ys = case xs of
    [] -> 0
  | x :: xr -> (case ys of
        y :: yr -> x * y + mDot xr yr
      | [] -> error "matrix: dot of unequal lengths").

mSum : (xs : List Int | measure xs) -> Int .
mSum xs = case xs of [] -> 0 | x :: r -> x + mSum r.

mTRows : (c : Int | measure c) -> List (List a) -> List (List a) .
mTRows c rss | c <= 0 = [].
mTRows c rss =
  map (fn xs -> xs ! 0) rss :: mTRows (c - 1) (map (fn xs -> base.removeAt 0 xs) rss).

mTranspose m =
  (r, c, m2) = mDims m;
  (rss, m3) = mAllRows m2;
  u = mFree m3;
  mFromRows (mTRows c rss).

# matvec: m (r x c) * xs (length c) -> (list of length r, m)
mMulVec m xs =
  (r, c, m2) = mDims m;
  u = mLenGuard (List.len xs) c;
  (rss, m3) = mAllRows m2;
  (map (fn row -> mDot row xs) rss, m3).

mLenGuard n c | n == c = 0.
mLenGuard n c = error "matrix: operand length {n} vs {c} cols".

# matmul: a (r x k) * b (k x c) -> (new r x c, a, b).  NATIVE: the
# cells columns go straight to Vector.mmul (VM.hs vecMatmul) -- an unboxed
# f64 triple loop when both matrices are inexact, the same cell loop
# over exact Values otherwise (integer Gram matrices stay exact
# bignums).  Bit-identical to the old list-row algebra by construction:
# the inner accumulation is mDot's fold shape, k descending from the
# exact-zero base.
mMul a b =
  (ra, ka, a2) = mDims a;
  (kb, cb, b2) = mDims b;
  u = mMulGuard ra ka kb cb;
  Mat r1 c1 va = a2;
  Mat r2 c2 vb = b2;
  (vo, va2, vb2) = Vector.Lin.mmul ra ka cb va vb;
  (Mat ra cb vo, Mat r1 c1 va2, Mat r2 c2 vb2).

mMulGuard ra ka kb cb | ka == kb = 0.
mMulGuard ra ka kb cb = error "matrix: mul {ra}x{ka} * {kb}x{cb} inner dims differ".

# ---- the operator surface ------------------------------------------------
# a + b / a - b   elementwise (same dims), both operands consumed
# a * b           matmul, both operands consumed (M.mul threads them back)
# m * v           matrix * Vector -> Vector (M.mulVec is the list form)
# Found by the operator resolver from the parameter types: no registration.
mZip f a b =
  (ra, ca, a2) = mDims a;
  (rb, cb, b2) = mDims b;
  u = mZipGuard ra ca rb cb;
  Mat r1 c1 va = a2;
  Mat r2 c2 vb = b2;
  Mat r1 c1 (f va vb).
mZipGuard ra ca rb cb | ra == rb, ca == cb = 0.
mZipGuard ra ca rb cb = error "matrix: {ra}x{ca} and {rb}x{cb} differ".
mMulC a b = (o, a2, b2) = mMul a b; u = mFree a2; u2 = mFree b2; o.
mMulVecC m v =
  (r, c, m2) = mDims m;
  (n, v2) = Vector.Lin.len v;
  u = mLenGuard n c;
  Mat r1 c1 cells = m2;
  (vo, cells2, v3) = Vector.Lin.mmul r c 1 cells v2;
  u2 = Vector.Lin.free cells2;
  u3 = Vector.Lin.free v3;
  vo.
MatOps = Struct {
  (+) = fn a b -> mZip Vector.Lin.Experimental.zipAdd a b,
  (-) = fn a b -> mZip Vector.Lin.Experimental.zipSub a b,
  (*) = fn a b -> mMulC a b
}.
MatVec = Struct {
  (*) = fn m v -> mMulVecC m v
}.

# column means: Numeric.div of two Ints is an F64
mColMeans m =
  (r, c, m2) = mDims m;
  (rss, m3) = mAllRows m2;
  (map (fn s -> Numeric.div s r) (mColSumsOf c rss), m3).

mColSumsOf c rss | c == 0 = [].
mColSumsOf c rss | mNil rss = mRep c 0.
mColSumsOf c rss = map (fn col -> mSum col) (mTRows c rss).

mFree m = Mat r c v = m; Vector.Lin.free v.

# fold over the cells column, row-major — with map, the JIT pair
mFold f z m = Mat r c v = m; (x, v2) = Vector.Lin.fold f z v; (x, Mat r c v2).

# ---- CSV -------------------------------------------------------------------

mCsvLines s = filter (fn l -> not (l == "")) (String.split 10 s).
mParseRow line = map (fn f -> base.pI f) (String.split 44 line).

# integer cells; blank lines ignored
mFromCsv s = mFromRows (map (fn l -> mParseRow l) (mCsvLines s)).

# first line is a header: (headerFields, matrix)
mFromCsvHeader s = case mCsvLines s of
    [] -> ([], mFromRows [])
  | h :: rest -> (String.split 44 h, mFromRows (map (fn l -> mParseRow l) rest)).

mJoinC : (xs : List a | measure xs) -> String .
mJoinC xs = case xs of
    [] -> ""
  | x :: rest -> (if mNil rest then "{x}" else "{x},{mJoinC rest}").

# render through BStr: an interpolation fold over a big matrix is the
# exact O(n^2) VStr trap the BStr tier exists for
mCsvRows : (rss : List (List a) | measure rss) -> BStr -> BStr .
mCsvRows rss b = case rss of
    [] -> b
  | xs :: rest -> mCsvRows rest (BStr.append "{mJoinC xs}{base.nl}" b).

mToCsv m =
  (rss, m2) = mAllRows m;
  (BStr.toStr (mCsvRows rss (BStr.new Unit)), m2).

mToCsvHeader hs m = (body, m2) = mToCsv m; ("{mJoinC hs}{base.nl}{body}", m2).

# ---- show (debug printing) -------------------------------------------------

mShowRows : (rss : List (List a) | measure rss) -> String .
mShowRows rss = case rss of
    [] -> ""
  | xs :: rest -> "  [{mJoinC xs}]{base.nl}{mShowRows rest}".

mShow m =
  (r, c, m2) = mDims m;
  (rss, m3) = mAllRows m2;
  ("{r}x{c}{base.nl}{mShowRows rss}", m3).

# ---- the public surface ----------------------------------------------------

M = Struct {
  fromRows   = fn rss -> mFromRows rss,
  fill       = fn r c x -> Mat r c (Vector.Lin.fromList (mRep (r * c) x)),
  free       = fn m -> mFree m,
  dims       = fn m -> mDims m,
  get        = fn i j m -> mGet i j m,
  set        = fn i j x m -> mSet i j x m,
  row        = fn i m -> mRow i m,
  col        = fn j m -> mCol j m,
  head       = fn n m -> mHead n m,
  selectRows = fn is m -> mSelectRows is m,
  selectCols = fn js m -> mSelectCols js m,
  map        = fn f m -> mMap f m,
  fold       = fn f z m -> mFold f z m,
  mapRow     = fn i f m -> mMapRow i f m,
  mapCol     = fn j f m -> mMapCol j f m,
  mapRows    = fn f m -> mMapRows f m,
  transpose  = fn m -> mTranspose m,
  mulVec     = fn m xs -> mMulVec m xs,
  mul        = fn a b -> mMul a b,
  colMeans   = fn m -> mColMeans m,
  fromCsv    = fn s -> mFromCsv s,
  fromCsvHeader = fn s -> mFromCsvHeader s,
  toCsv      = fn m -> mToCsv m,
  toCsvHeader = fn hs m -> mToCsvHeader hs m,
  show       = fn m -> mShow m
}.
