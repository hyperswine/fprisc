# Preconditions and `require` in Sol mean what they mean natively: one proved
# false is refused before anything runs (v1.0 semantics §7 rule 2), one left
# undecided is a run-time check that names its caller, one proved true is
# neither. A refused site carries no check, so dropping the refusal would run it.
H = use "helpers".
must what ok detail = if ok then Unit else error "sol-preconds: {what}\n{detail}".
half = "half : (n : Int | n > 0) -> Int .\nhalf n = n / 2.\n".
pos = "Pos = Refine (n : Int | n > 0).\ndbl : Pos -> Int .\ndbl n = n * 2.\n".
sol ctx argv = (root, work) = ctx; unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr","sol"] argv) work [("FPR_HOME",root),("SOL_CACHE_DIR","{work}/cache"),("XDG_CACHE_HOME","{work}/cache")] "" 120000)).
script ctx text = (root, work) = ctx; _ = unwrap (Proc.runNow (ProcessSpec ["rm","-f","{work}/s.sol"] "" [] "" 5000));
  _ = H.writeFile "{work}/s.sol" (unwrap (Utf8.encode text)); sol ctx ["s.sol"].
refused ctx text needle = ProcessResult c o e = script ctx text;
  must "not refused: {text}" (c != 0 and o == "" and String.contains "PRECONDITION: ERRORS" e and String.contains needle e) "exit {c}\n{o}{e}".
checked ctx text needle = ProcessResult c o e = script ctx text;
  must "not checked: {text}" (c != 0 and not (String.contains "PRECONDITION: ERRORS" e) and String.contains needle e) "exit {c}\n{o}{e}".
runs ctx text want = ProcessResult c o e = script ctx text;
  must "does not run: {text}" (c == 0 and String.trim o == want) "exit {c}\n{o}{e}".
>! root = H.root Unit; work = tempDir "fpr-sol-preconds"; ctx = (root, work);
  _ = refused ctx "> _ = require (1 > 2) \"no\"; print 1.\n" "require (1 > 2) is false here";
  _ = refused ctx ">! _ = require (1 > 2) \"no\"; print 1.\n" "require (1 > 2) is false here";
  _ = refused ctx "> print ([1,2] ! 2).\n" "`(!)` requires `i >= 0 and i < 2`, which is false here: this call passes `2` for `i`." >>
      refused ctx "> print (String.at \"é\" 2).\n" "`String.at` requires `i >= 0 and i < 2`, which is false here: this call passes `2` for `i`." >>
      refused ctx "> print (Vector.get 3 (Vector.fromList [1,2,3])).\n" "`Vector.get` requires `i >= 0 and i < 3`, which is false here: this call passes `3` for `i`.";
  _ = refused ctx "> v = Vector.fromList [1]; print (Vector.set 1 0 v).\n" "`Vector.set` requires `i >= 0 and i < 1`, which is false here: this call passes `1` for `i`.";
  _ = runs ctx "> print (String.at \"é\" 1).\n" "169" >>
      refused ctx "{half}> print (half 0).\n" "`half` requires" >>
      refused ctx "{half}g n = if n < 0 then half n else 1.\n> print (g 3).\n" "g: `half` requires" >>
      refused ctx "{half}main = print (half 0).\n" "main: `half` requires" >>
      refused ctx "{pos}> print (dbl 0).\n" "`dbl` requires" >>
      refused ctx "Pos = Refine (n : Int | n > 0).\nW = Type (W Pos | Z).\n> print (W 0).\n" "`W` requires `n > 0`, which is false here: this call passes `0` for `n`." >>
      checked ctx "Pos = Refine (n : Int | n > 0).\nW = Type (W Pos | Z).\nmk n = W n.\n> print (mk (0 - 1)).\n" "precondition violated: W requires (n > 0), got n=-1" >>
      runs ctx "Pos = Refine (n : Int | n > 0).\nW = Type (W Pos | Z).\nget w = case w of W p -> p | Z -> 0.\n> print (get (W 3)).\n" "3" >>
      refused ctx "> print (1 / 0).\n" "divisor != 0";
  # nothing before a refused statement runs either
  _ = refused ctx "{half}> print \"first\".\n> print (half 0).\n" "`half` requires" >>
      must "a write before a refused statement landed" (not (H.isFile "{work}/first.txt")) "" >>
      refused ctx "{half}> writePath \"first.txt\" \"x\".\n> print (half 0).\n" "`half` requires" >>
      must "a write before a refused statement landed" (not (H.isFile "{work}/first.txt")) "";
  ProcessResult ec eo ee = sol ctx ["-e","_ = require (1 > 2) \"no\"; print 1"];
  _ = must "-e" (ec != 0 and eo == "" and String.contains "is false here" ee) "exit {ec}\n{eo}{ee}";
  # a contract in another module, called with a false argument
  _ = H.writeFile "{work}/lib.sol" (unwrap (Utf8.encode half)) >>
      refused ctx "L = use \"lib\".\n> print (L.half 0).\n" "requires" >>
      checked ctx "{half}> print (half (String.len \"\")).\n" "half requires (n > 0), got n=0";
  _ = checked ctx "> n = String.len \"\"; _ = require (n > 0) \"no\"; print n.\n" "requirement violated";
  _ = checked ctx "f n = _ = require (n > 2) \"why\"; n.\n> print (f 1).\n" "requirement violated: n > 2 (in f): why";
  _ = runs ctx "{half}{pos}> _ = require (3 > 2) \"ok\"; print \"\{half 8} \{dbl 4}\".\n" "4 8";
  _ = runs ctx "{half}g n = if n > 1 then half n else 0.\n> print (g 0 + g 6).\n" "3";
  # a refined result is a postcondition (Int amendment A5)
  _ = refused ctx "Pos = Refine (n : Int | n > 0).\nz : Int -> Pos .\nz x = 0.\n> print (z 1).\n" "z: the result type ensures (result > 0), which is false at this return" >>
      checked ctx "Pos = Refine (n : Int | n > 0).\nr : Int -> Pos .\nr x = x - 1.\n> print (r 1).\n" "postcondition violated: r ensures result > 0, got result=0" >>
      refused ctx "NonEmpty = Refine (s : String | len s > 0).\nBox = Type (Box NonEmpty).\n> print (Box \"\").\n" "`Box` requires `len s > 0" >>
      refused ctx "Items = Refine (xs : List Int | len xs > 0).\nBox = Type (Box Items).\n> print (Box []).\n" "`Box` requires `len xs > 0";
  # A nested call may discharge the consumer only because the producer
  # still checks its own promise, including inside a constructor.
  producer = "{pos}r : Int -> Pos .\nr x = x - 1.\n";
  _ = checked ctx "{producer}> print (dbl (r 1)).\n" "postcondition violated: r ensures result > 0" >>
      checked ctx "{producer}Box = Type (Box Pos).\n> print (Box (r 1)).\n" "postcondition violated: r ensures result > 0" >>
      runs ctx "{producer}> print (dbl (r 3)).\n" "4";
  _ = runs ctx "{pos}s : Int -> Pos .\ns x = if x > 0 then x else 1.\n> k = s 0; print (dbl k).\n" "2";
  # the REPL reports it and goes on
  ProcessResult rc ro re = unwrap (Proc.runNow (ProcessSpec ["{root}/fpr","sol","--repl"] work [("FPR_HOME",root),("SOL_CACHE_DIR","{work}/cache")] "> print 11.\n> print (12 / 0).\n> print 13.\n" 120000));
  must "repl" (String.contains "11" ro and String.contains "13" ro and String.contains "which is false here" (ro + re)) "exit {rc}\n{ro}{re}" >>
  print "sol_preconds: refused, checked and proved as native: PASS".
