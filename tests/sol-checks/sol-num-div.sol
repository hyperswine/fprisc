# Num.div is true division of two Ints and answers an F64, with the JIT on or
# off; a fraction never passes for an Int (docs/2026-12-01-SOL-NUM-DIV.md).
H = use "helpers".
must what ok detail = if ok then Unit else error "sol-num-div: {what}\n{detail}".
script ctx jit text = (root, work) = ctx; _ = unwrap (Proc.runNow (ProcessSpec ["rm","-f","{work}/s.sol"] "" [] "" 5000));
  _ = H.writeFile "{work}/s.sol" (unwrap (Utf8.encode text));
  unwrap (Proc.runNow (ProcessSpec ["{root}/fpr","sol","s.sol"] work [("FPR_HOME",root),("SOL_CACHE_DIR","{work}/cache"),("XDG_CACHE_HOME","{work}/cache"),("SOL_JIT",jit)] "" 120000)).
runs ctx text want = _ = List.map (fn jit -> ProcessResult c o e = script ctx jit text;
    must "JIT {jit}: {text}" (c == 0 and String.trim o == want) "exit {c}\n{o}{e}") ["0", "1"]; Unit.
refused ctx text = ProcessResult c o e = script ctx "0" text;
  must "not refused: {text}" (c != 0 and o == "" and String.contains "Type mismatch" e) "exit {c}\n{o}{e}".
>! root = H.root Unit; work = tempDir "fpr-sol-num-div"; ctx = (root, work);
  _ = runs ctx "> print (F64.str (Num.div 7 2 + 1.0)).\n" "4.5";
  _ = runs ctx "> print (F64.str (Num.div 1 0)).\n> print (F64.str (Numeric.div 0 0)).\n" "Inf\nNaN";
  _ = runs ctx "> print (F64.str (Numeric.div 1 4)).\n" "0.25";
  _ = runs ctx "> print (F64.str (Numeric.inexact 3 / 2.0)).\n" "1.5";
  _ = runs ctx "> v = Vector.Lin.map (fn x -> Num.div x 4) (Vector.Lin.fromList (List.range 1 400));\n  (s, w) = Vector.Lin.fold (fn a x -> a + x) 0.0 v;\n  _ = Vector.Lin.free w;\n  print (F64.str s).\n" "20050";
  _ = refused ctx "f : Int -> Int .\nf x = Num.div x 2.\n> print (f 7).\n";
  _ = refused ctx "> print (str (Num.div 7 2 + 1)).\n";
  _ = refused ctx "> print (str (Num.div 7.0 2)).\n";
  _ = refused ctx "> print (str (Numeric.inexact 3 + 1)).\n";
  _ = runs ctx "> print (str (isOk (Try.parseNum \"7\"), isOk (Try.parseNum \"2.5\"), isOk (Try.parseNum \"1e3\"), isOk (Try.parseF64 \"2.5\"))).\n" "(True, False, False, True)";
  print "sol_num_div: F64 result, JIT on and off; not an Int: PASS".
