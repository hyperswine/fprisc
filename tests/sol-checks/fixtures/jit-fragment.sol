# Run by sol-jit-fragment.sol with the JIT on and off, which must print the same.
# Every pass is over 64 rows, so each one is a kernel: none may be refused.
Row = Record { a : Int, b : Int }.
Marked = Record { a : Int, hot : Bool }.

row : Int -> Row .
row i = { a = i, b = i * 3 - 50 }.
word : Bool -> String .
word b = case b of True -> "yes" | False -> "no".
over : (Int -> Row -> Int) -> Int .
over step = (s, v) = Vector.Lin.fold step 0 (Vector.Lin.map row (Vector.Lin.range (0 - 90) 90));
  _ = Vector.Lin.free v; s.
real : (F64 -> Row -> F64) -> F64 .
real step = (s, v) = Vector.Lin.fold step 0.0 (Vector.Lin.map row (Vector.Lin.range (0 - 90) 90));
  _ = Vector.Lin.free v; s.
flag : (Bool -> Row -> Bool) -> Bool -> String .
flag step z = (s, v) = Vector.Lin.fold step z (Vector.Lin.map row (Vector.Lin.range (0 - 90) 90));
  _ = Vector.Lin.free v; "{s} {word s}".

# % rounds down for either sign, like /; ^ is over Num.trunc and %.
rem7 : Int -> Row -> Int .
rem7 s r = s * 3 % 1000003 + r.a % 7 + r.b % (0 - 5).
power : Int -> Row -> Int .
power s r = s + r.a ^ 3 - r.b ^ 2 + 2 ^ (r.a % 9).
halves : F64 -> Row -> F64 .
halves s r = s * 0.5 + F64.ofInt r.a / F64.ofInt (r.b * r.b + 1).

# The Bool functions, a helper that answers one, and Bools as state and capture.
# A kernel hands a helper the fields it needs: passing the whole row is refused.
both : Int -> Row -> Int .
both s r = if r.a > 3 and r.b < 90 then s + r.a else s.
either : Int -> Row -> Int .
either s r = if r.a > 80 or not (r.b > 0 - 200) or xor (r.a < 0) (r.b < 0) then s + 1 else s.
warm : Int -> Int -> Bool .
warm a b = if a > 60 then True else if a < 0 - 60 then False else b % 2 == 0.
hot : Row -> Bool .
hot r = warm r.a r.b.
helped : Int -> Row -> Int .
helped s r = if warm r.a r.b then s + r.a else if warm r.b r.a == False then s - 1 else s.
every : Bool -> Row -> Bool .
every ok r = ok and r.a < 91.
some : Bool -> Row -> Bool .
some ok r = ok or r.a == 91.
gated : Bool -> Int -> Row -> Int .
gated on s r = if on then s + r.a * r.a else s - 1.

# A Bool leaves a kernel as True or False: read each one three ways.
seen : List Bool -> String .
seen bs = yes = List.fold (fn n b -> if b then n + 1 else n) 0 bs;
  same = List.fold (fn n b -> if b == (3 > 2) then n + 1 else n) 0 bs;
  "{List.len bs} {yes} {same} {word (bs ! 0)} {word (bs ! (List.len bs - 1))}".
big : Int -> Bool .
big x = x > 60.
odd : Int -> Bool .
odd x = x % 2 == 1 and not (x == 5).
mark : Row -> Marked .
mark r = { a = r.a % 10, hot = warm r.a r.b }.
rows : Unit -> Vector 1 Row .
rows u = Vector.Lin.map row (Vector.Lin.range (0 - 90) 90).

> print "folds: {over rem7} {over power} {F64.str (real halves)} {over both} {over either} {over helped}";
  print "state: {flag every True}, {flag some False}, {flag some True}";
  print "capture: {over (gated True)} {over (gated False)}".

> xs = List.range (0 - 90) 90;
  print "list map: {seen (List.map big xs)}, {seen (List.map odd xs)}";
  print "list filter: {List.filter odd xs}";
  print "vector map: {seen (Vector.Lin.toList (Vector.Lin.map hot (rows Unit)))}".

> marked = Vector.Lin.toList (Vector.Lin.push { a = 1, hot = True } (Vector.Lin.map mark (rows Unit)));
  print "field: {seen (List.map (fn m -> m.hot) marked)} {List.map (fn m -> m.a) marked}".

> kept = Vector.Lin.toList (Vector.Lin.filter hot (rows Unit));
  print "vector filter: {List.map (fn r -> r.a) kept}".
