# Intent: std/list's and std/vector's parallel collections on the Sol VM: `parMap` and
# `parMapReduce` have to agree with the serial versions, in order, when nested and when
# empty. With `fail` a worker's callback stops the program, and with `recover` only the
# actor that called it.
L = use "std/list".
V = use "std/vector".
T = use "std/typedactor".
choose a b = if a.score >= b.score then a else b.
score x = {score=x % 11,index=x}.
mark x = if x % 128 == 0 then "[{x}]" else "".
join a b = "{a}{b}".
nested x = if x == 0 then L.sum (L.parMap (fn y -> y) (L.range 1 256)) else x.
check pass = if pass then Unit else error "parallel collection mismatch".
failWorker self =
  L.parMap (fn x -> if x == 130 then error "parallel callback failed" else x) (L.range 0 1026) >>
  Unit.
main =
  _ = check (L.parMapGrain 1 mark [0,128,256] == ["[0]","[128]","[256]"]) >>
      check (V.parMapReduceGrain 1 mark join "" (Vector.Lin.fromList [0,128,256]) == "[0][128][256]") >>
      check (Vector.Lin.toList (V.parMapGrain 1 mark (Vector.Lin.fromList [128,0])) == ["[128]","[0]"]) >>
      check (L.parMapReduceGrain 0 mark join "" [0,128] == "[0][128]");
  xs = L.range 0 1026;
  _ = check (L.parMap nested xs == L.map nested xs) >>
      check (Vector.Lin.toList (V.parMap nested (Vector.Lin.fromList xs)) == L.map nested xs);
  z = {score=0 - 1,index=0 - 1};
  _ = check (L.parMapReduce score choose z xs == score 10) >>
      check (V.parMapReduce score choose z (Vector.Lin.fromList xs) == score 10) >>
      check (L.parMapReduce mark join "" xs == V.parMapReduce mark join "" (Vector.Lin.fromList xs)) >>
      check (V.parMapReduce mark join "" (Vector.Lin.fromList []) == "") >>
      check (L.parMapReduce mark join "" [] == "");
  case args Unit of
    ["fail"] -> _ = L.parMap (fn x -> if x == 130 then error "parallel callback failed" else x) xs; Unit
  | ["recover"] ->
      dying = spawn failWorker;
      _ = T.withMailbox (fn self -> case receiveFromRes self dying of Err why -> Unit | Ok msg -> error "missing failure") >>
          check (V.parMapReduce score choose z (Vector.Lin.fromList xs) == score 10);
      print "Sol parallel recovered"
  | _ -> print "Sol parallel collections agree".
