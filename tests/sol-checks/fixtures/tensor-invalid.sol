lib = use "../../../sol/lib/tensor".
T = lib.T.
bad mode = case mode of
    "extent" -> T.fromList [0 - 1] []
  | "count" -> T.fromList [2,2] [1,2]
  | "reshape" -> T.reshape [2] (T.fromList [] [1])
  | "axis" -> T.sum 1 (T.fromList [1] [1])
  | "broadcast" -> T.add (T.fromList [0] []) (T.fromList [2] [2,3])
  | "inner" -> T.matmul (T.fromList [1,2] [1,2]) (T.fromList [1,2] [3,4])
  | _ -> error "unknown test".
> print (T.toList (bad ((args Unit) ! 0))).
