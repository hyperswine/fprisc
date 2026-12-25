# the persistent Vector in Sol prints what native does (tests/std/pvector.expected,
# checked natively by std-golden), and an index past the end stops both.
H = use "helpers".
must what ok detail = if ok then Unit else error "pvector: {what}\n{detail}".
inDir root dir args = unwrap (Proc.runNow (ProcessSpec ("{root}/fpr" :: args) dir [("FPR_HOME",root)] "" 300000)).
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-pvector";
  ProcessResult c o e = inDir root work ["sol","{root}/tests/std/solpvector.sol"];
  want = readPath "{root}/tests/std/pvector.expected";
  _ = must "solpvector.sol output" (c == 0 and o == want) "--- want\n{want}--- got\n{o}{e}";
  _ = H.writeFile "{work}/oob.sol" (unwrap (Utf8.encode "get i = Vector.get i (Vector.fromList [1, 2, 3]).\n> print (get 3).\n"));
  ProcessResult sc so se = inDir root work ["sol","{work}/oob.sol"];
  _ = must "Sol: Vector.get past the end stops" (sc != 0 and String.contains "precondition violated: Vector.get requires (i >= 0 and i < " "{so}{se}") "{so}{se}";
  _ = H.writeFile "{work}/oob.fpr" (unwrap (Utf8.encode "change i =\n  v = Vector.fromList [1, 2, 3];\n  w = Vector.set i 9 v;\n  print (str w).\nmain = change 3.\n"));
  ProcessResult bc bo be = inDir root work ["build","{work}/oob.fpr","-o","{work}/oob"];
  _ = must "oob.fpr builds" (bc == 0) "{bo}{be}";
  ProcessResult rc ro re = H.call ["{work}/oob"] [] 20000;
  _ = must "native: Vector.set past the end stops" (rc != 0 and String.contains "precondition violated: Vector.set requires (i >= 0 and i < " "{ro}{re}") "{ro}{re}";
  print "pvector: Sol matches native, out-of-range get/set stop PASS".
>! main Unit.
