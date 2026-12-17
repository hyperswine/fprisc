lib = use "../../sol/lib/tensor".
T = lib.T.
matrix u = T.fromList [2,3] [1,2,3,4,5,6].
expect t dims cells =
  (ds, t2) = T.shape t;
  xs = T.toList t2;
  if ds == dims and xs == cells then Unit else error "tensor result {ds} {xs}".
> expect (T.transpose 0 1 (matrix Unit)) [3,2] [1,4,2,5,3,6].
> expect (T.add (matrix Unit) (T.fromList [3] [10,20,30])) [2,3] [11,22,33,14,25,36].
> expect (T.mul (T.fromList [] [2]) (matrix Unit)) [2,3] [2,4,6,8,10,12].
> expect (T.sum 1 (matrix Unit)) [2] [6,15].
> expect (T.sum 0 (T.transpose 0 1 (matrix Unit))) [2] [6,15].
> expect (T.sum 1 (T.fromList [2,0] [])) [2] [0,0].
> expect (T.reshape [6] (T.transpose 0 1 (matrix Unit))) [6] [1,4,2,5,3,6].
> expect (T.map (fn x -> x * x) (matrix Unit)) [2,3] [1,4,9,16,25,36].
> expect (T.matmul (T.fromList [2,1,2] [2,3,4,5]) (matrix Unit)) [2,1,3] [14,19,24,24,33,42].
> expect (T.matmul (matrix Unit) (T.transpose 0 1 (matrix Unit))) [2,2] [14,32,32,77].
> expect (T.add (T.fromList [2,1,2] [1,2,3,4]) (T.fromList [1,2,1] [10,20])) [2,2,2] [11,12,21,22,13,14,23,24].
> expect (T.add (T.fromList [2,0] []) (T.fromList [1] [3])) [2,0] [].
> expect (T.sum 0 (T.fromList [3] [1,2,3])) [] [6].
> expect (T.matmul (T.fromList [2,0] []) (T.fromList [0,3] [])) [2,3] [0,0,0,0,0,0].
> expect (T.matmul (T.fromList [0,2,3] []) (T.fromList [3,1] [1,1,1])) [0,2,1] [].
> expect (T.transpose 0 2 (T.fromList [2,1,3] [1,2,3,4,5,6])) [3,1,2] [1,4,2,5,3,6].
> expect (T.add (T.fromList [] [3]) (T.fromList [] [4])) [] [7].
> floatCells = T.toList (T.addF64 (T.fromList [2] [1.25, 2.5]) (T.fromList [] [0.5]));
  if List.map F64.str floatCells == ["1.75","3"] then Unit else error "float broadcast".
> floatProduct = T.toList (T.matmul (T.fromList [1,2] [1.5,2.0]) (T.fromList [2,1] [2.0,3.0]));
  if List.map F64.str floatProduct == ["9"] then Unit else error "float product".
> floatSums = T.toList (T.sumF64 1 (T.mulF64 (T.fromList [2,2] [1.0,2.0,3.0,4.0]) (T.fromList [] [0.5])));
  if List.map F64.str floatSums == ["1.5","3.5"] then Unit else error "float sums".
> print "tensor checks passed".
H = use "helpers".
refuse root pair =
  (mode, why) = pair;
  ProcessResult code out err = H.call ["{root}/fpr","sol","{root}/tests/sol-checks/fixtures/tensor-invalid.sol",mode] [("FPR_HOME",root)] 30000;
  if code != 0 and String.contains "tensor: {why}" (out + err) then Unit else error "unexpected {mode} result: {out}{err}".
>! _ = List.map (refuse (H.root Unit)) [("extent","negative dimension"),("count","wrong number of cells"),
     ("reshape","reshape changes cell count"),("axis","axis out of range"),("broadcast","incompatible dimensions"),
     ("inner","matmul inner dimensions differ")];
   print "tensor refusals passed".
