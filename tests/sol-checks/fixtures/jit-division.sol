half : Int -> Int .
half x = x / 2.
vary : Int -> Int .
vary x = 3000 / x.
plus : Int -> Int -> Int .
plus a b = a + b.
> print (List.fold plus 0 (List.map half (List.range 1 400))).
> print (List.fold plus 0 (List.map vary (List.range 1 400))).
> print (List.fold plus 0 (List.map half (List.range (0 - 400) (0 - 1)))).
