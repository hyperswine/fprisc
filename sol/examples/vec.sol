# vec.sol — the linear SoA Vector.
# Student records decompose into columns automatically: {age, name} (sorted
# field order) stores as an unboxed i64 ages column + a boxed names column.
# Every op consumes the vector and hands one back — the linearity checker
# rejects any use-after-consume at compile time.

Student = {age : Int, name : String}.

iota : (k : Int | measure k) -> List Int .
iota k | k <= 0 = [].
iota k = k :: iota (k - 1).

mkStudent i = {age = 17 + (i - (i / 40) * 40), name = "student{i}"}.
plus a b = a + b.

# build: push_back with doubling realloc, entirely in place (linear!)
fill : (Vector _) -> (i : Int | measure (lim - i)) -> (lim : Int) -> (Vector _) .
fill v i lim | i > lim = v.
fill v i lim = fill (Vector.push (mkStudent i) v) (i + 1) lim.

> v = fill (Vector.new Unit) 1 500;
  (n, v2) = Vector.len v;
  u = print "students: {n}";

  # explicit access RECONSTRUCTS the product from the columns (slower path)
  (s, v3) = Vector.get 2 v2;           # 0-based: the third row, mkStudent 3
  u2 = print "student 3 reconstructed: age {s.age}, {s.name}";

  # DUALIZED filter: the predicate runs natively over the ages column only;
  # kept-row indices come back and ALL columns (incl. names) gather by row
  adults = Vector.filter (fn s -> s.age >= 18) v3;
  (m, adults2) = Vector.len adults;
  u3 = print "adults: {m}";
  (a1, adults3) = Vector.get 0 adults2;
  u4 = print "first adult: {a1.name} age {a1.age}";

  # DUALIZED map: fn s -> s.age + 1 becomes (cols, i) -> ages[i] + 1
  aged = Vector.map (fn s -> s.age + 1) adults3;
  (total, aged2) = Vector.fold plus 0 aged;
  u5 = print "sum of adult ages+1: {total}";
  Vector.free aged2.

# scalar int vectors: same machinery, one unboxed column
> nums = Vector.fromList (iota 1000);
  doubled = Vector.map (fn x -> x * 2) nums;
  (s, d2) = Vector.fold plus 0 doubled;
  u = print "sum doubled 1..1000: {s}";
  (first, d3) = Vector.get 0 d2;
  _ = Vector.free d3;
  first.
