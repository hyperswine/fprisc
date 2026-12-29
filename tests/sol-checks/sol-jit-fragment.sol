# What a compiled Sol loop accepts, and that compiling never changes an answer.
# %, ^, and, or, not, True, False and F64.ofInt must stay compiled: %, for one,
# is a prelude function, and a new primitive in its body once sent every loop
# using it to the interpreter with no sign but the time. A Bool that leaves a
# kernel must be True or False: `List.map (fn x -> x > 60)` answered the Int 1
# from 64 elements on, which a `case` reads as False. A kernel that stops must
# panic in the program's own words.
H = use "helpers".
must what ok detail = if ok then Unit else error "sol-jit-fragment: {what}\n{detail}".
run : (String, String) -> String -> String -> ProcessResult .
run ctx jit path = (root, work) = ctx;
  unwrap (Proc.runNow (ProcessSpec ["{root}/fpr","sol",path] root
    [("FPR_HOME",root),("SOL_CACHE_DIR","{work}/cache"),("XDG_CACHE_HOME","{work}/cache"),
     ("SOL_GPU","0"),("SOL_JIT",jit),("SOL_JIT_STATS","1")] "" 120000)).
script : (String, String) -> String -> String .
script ctx text = (_, work) = ctx; path = "{work}/s.sol"; _ = unwrap (Proc.runNow (ProcessSpec ["rm","-f",path] "" [] "" 5000));
  H.writeFile path (unwrap (Utf8.encode text)) >> path.
same ctx what path = ProcessResult c0 o0 e0 = run ctx "0" path; ProcessResult c1 o1 e1 = run ctx "1" path;
  must "{what}: the interpreter failed" (c0 == 0) "{o0}{e0}" >>
  must "{what}: the JIT changed the answer" (c1 == 0 and o1 == o0) "JIT off:\n{o0}\nJIT on:\n{o1}{e1}" >>
  must "{what}: a pass was not compiled" (String.contains " declines=0 " e1 and not (String.contains " calls=0 " e1)) e1.
panics ctx what text why = path = script ctx text;
  must what (List.all (fn jit -> ProcessResult c o e = run ctx jit path; c != 0 and String.contains why "{o}{e}") ["0", "1"]) why.
>! root = H.root Unit; work = tempDir "fpr-sol-jit-fragment"; ctx = (root, work);
  same ctx "fragment" "tests/sol-checks/fixtures/jit-fragment.sol";
  # past 64 bits a kernel stops and the interpreter answers exactly
  same ctx "wide %" (script ctx "far : Int -> Int .\nfar x = (x * 9007199254740993) % 1000003.\n> print (List.map far (List.range 1 2000)).\n");
  same ctx "lowest %" (script ctx "low : Int -> Int .\nlow x = (x - 9223372036854775807) % 3.\n> print (List.map low (List.range (0 - 1) 99)).\n");
  # so does a float too large for 64 bits, and a NaN: these once answered 2^63 - 1 and 0
  same ctx "far floor" (script ctx "far : Int -> Int .\nfar x = Num.floor (F64.ofInt x * 100000000000000000.0) - Num.round (F64.ofInt x * 0.5).\n> print (List.map far (List.range (0 - 99) 99)).\n");
  same ctx "floor of a NaN" (script ctx "ratio : Int -> Bool .\nratio x = Num.floor (F64.ofInt x / F64.ofInt x) == 1.\n> print (List.filter ratio (List.range (0 - 40) 40)).\n");
  panics ctx "% by zero" "f : Int -> Int .\nf x = 9 % (x - 70).\n> print (List.map f (List.range 1 99)).\n" "(%): division by zero";
  panics ctx "/ by zero" "f : Int -> Int .\nf x = 9 / (x - 70).\n> print (List.map f (List.range 1 99)).\n" "division by zero";
  panics ctx "error" "f : Int -> Int .\nf x = if x % 70 == 0 and x > 0 then error \"seventy is not allowed\" else x.\n> print (List.map f (List.range 1 99)).\n" "seventy is not allowed";
  print "sol-jit-fragment: compiled, same answers, same panics: PASS".
