# tests/std/pvector.fpr in Sol: the persistent Vector (Sol.VM VPVec) prints
# exactly tests/std/pvector.expected.  Run by tests/sol-checks/pvector.sol.
pvecCheck u =
  v = Vector.fromList [1, 2, 3];
  w = Vector.set 1 20 v;
  x = Vector.push 4 w;
  _ = print "len {Vector.len v} {Vector.len w} {Vector.len x}";
  _ = print "get {Vector.get 1 v} {Vector.get 1 w} {Vector.get 3 x}";
  _ = print "versions {str v} {str w} {str x}";
  _ = print "map {Vector.toList (Vector.map (fn a -> a * 10) x)}";
  _ = print "fold {Vector.fold (fn acc a -> acc + a) 0 x}";
  _ = print "filter {Vector.toList (Vector.filter (fn a -> a > 2) x)} {Vector.toList (Vector.filter (fn a -> a > 99) x)}";
  _ = print "eq {v == Vector.fromList [1, 2, 3]} {v == w} {Vector.fromList [] == Vector.filter (fn a -> a > 99) v}";
  e = Vector.fromList [];
  _ = print "empty {Vector.len e} {str (Vector.push 7 e)} {Vector.len e}";
  s = Vector.fromList ["a", "b"];
  _ = print "strings {Vector.toList (Vector.push "c" s)} {Vector.toList s}";
  n = Vector.fromList [Vector.fromList [1], Vector.fromList [2, 3]];
  _ = print "nested {str n} {Vector.len (Vector.get 1 n)}";
  big = Vector.fromList (Vector.Lin.toList (Vector.Lin.range 0 999));
  _ = print "big {Vector.len big} {Vector.get 999 big} {Vector.fold (fn acc a -> acc + a) 0 big}";
  f = Vector.Lin.freeze (Vector.Lin.fromList [5, 6, 7]);
  print "freeze {Vector.toList f} {Vector.len f}".
> pvecCheck Unit.
