M = use "../../../sol/lib/ml".
> x = M.fill [2,2] 1f;
  case args Unit of
    ["shape"] -> print (M.bytes (M.reshape [3] x))
  | ["inner"] -> print (M.bytes (M.matmul x (M.fill [3,2] 1f)))
  | ["adamBuffer"] -> e = Bytes.empty Unit; print (Bytes.len (Packed.trainAdam 2 3 4 1 1 1 0.01f e e e e e e))
  | ["adamShape"] -> b = M.vector [0f,0f]; (w,_,_,_) = M.trainAdam 1 1 0.01f x b x b x b; print (M.bytes w)
  | ["adamRate"] -> b = M.vector [0f,0f]; (w,_,_,_) = M.trainAdam 1 1 0f x x x b x b; print (M.bytes w)
  | ["dense"] -> e = Bytes.empty Unit; print (Bytes.len (Packed.dense 2 3 2 1 1 e e e e e))
  | ["activation"] -> print (M.bytes (M.denseAct 3 x (M.vector [1f,1f]) x))
  | ["product"] -> print (Bytes.len (Packed.mmt 3 2 2 2 (Packed.fill 4 1f) (Packed.fill 4 1f)))
  | ["adamCells"] -> print (Bytes.len (Packed.adam 0.1f 1f 1f (Packed.fill 4 1f) (Packed.fill 4 1f) (Packed.fill 4 1f) (Packed.fill 3 1f)))
  | ["bytes"] -> print (M.bytes (M.fromBytes [2,2] (unwrap (Bytes.fromList [1,2,3]))))
  | ["buffer"] -> print (Bytes.len (Packed.mm 2 2 2 (Bytes.empty Unit) (Bytes.empty Unit)))
  | _ -> print (F32.str (M.widen (M.BFloat 65536))).
