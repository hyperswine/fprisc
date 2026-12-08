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
  _ = H.writeFile "{work}/oob.sol" (unwrap (Utf8.encode "> print (Vector.get 3 (Vector.fromList [1, 2, 3])).\n"));
  ProcessResult sc so se = inDir root work ["sol","{work}/oob.sol"];
  _ = must "Sol: Vector.get past the end stops" (sc != 0 and Str.contains "Vector.get: index out of range" "{so}{se}") "{so}{se}";
  _ = H.writeFile "{work}/oob.fpr" (unwrap (Utf8.encode "main =\n  v = Vector.fromList [1, 2, 3];\n  w = Vector.set 3 9 v;\n  print (str w).\n"));
  ProcessResult bc bo be = inDir root work ["build","{work}/oob.fpr","-o","{work}/oob"];
  _ = must "oob.fpr builds" (bc == 0) "{bo}{be}";
  ProcessResult rc ro re = H.call ["{work}/oob"] [] 20000;
  _ = must "native: Vector.set past the end stops" (rc != 0 and Str.contains "Vector.set: index out of range" "{ro}{re}") "{ro}{re}";
  print "pvector: Sol matches native, out-of-range get/set stop PASS".
>! main Unit.
