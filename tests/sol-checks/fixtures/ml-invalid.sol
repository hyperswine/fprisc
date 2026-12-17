M = use "../../../sol/lib/ml".
> x = M.fill [2,2] 1f;
  case args Unit of
    ["shape"] -> print (M.bytes (M.reshape [3] x))
  | ["inner"] -> print (M.bytes (M.matmul x (M.fill [3,2] 1f)))
  | ["buffer"] -> print (Bytes.len (Packed.mm 2 2 2 (Bytes.empty Unit) (Bytes.empty Unit)))
  | _ -> print (F32.str (M.widen (M.BFloat 65536))).
