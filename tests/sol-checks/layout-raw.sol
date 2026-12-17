# C6 stage 3a/3b: the raw-field masks (fpr_layout_raw) and the walkers that read them. A constructor field declared
# F64 or F32 holds the float's bit pattern, never a pointer; the root image says so
# per (tid, variant), with the F32 fields among them, beside the layout table, and the runtime registers it. A type
# variable is not marked, even where it is instantiated at F64. The check reads
# the emitted rows, then runs a program that sends such a cell between actors in a
# FPR_LAYOUT_CHECK build, whose report must name the mask the runtime looked up.
# Then the walkers (3b): an F64 whose bits are 2^40 + 4096, an address in the heap
# on many hosts, crosses a send, prints, and compares; float fields compare as IEEE
# values (0.0 == -0.0, NaN != NaN) and print as floats. Before the masks, printing
# such a value dereferenced the float as a header (a segfault).
# The print guard looks through nominal definitions: a float a mask does not cover
# (a `List F64` field, a parameter instantiated at F64) is refused at compile time
# rather than rendered from raw bits (it segfaulted before), while a nominal whose
# float fields are all declared F64/F32, nested or not, still prints.
H = use "helpers".
fixture = "profile base.\nT = use \"std/typedactor\".\nP = Type (P F64 Int | Q Int).\nW a = Type (W a F64 F32 a).\n" +
  "echo parent me = case receiveRes me of\n    Ok v -> send parent (Ok v)\n  | Err why -> send parent (Err why).\n" +
  "main = T.withMailbox (fn self ->\n  me = T.address self;\n  child = spawn (echo me);\n  w = W 1 0.5 (F32.ofF64 0.25) 2;\n" +
  "  _ = send child (Ok [P 2.5 3, Q 4]);\n  case receiveRes self of\n    Ok [P a b, Q c] -> (case w of W x f g y -> print ((case F64.toInt (a * 2.0) of Some n -> n | None -> 0) + b + c + x + y))\n  | _ -> print 0).\n".
walk = "profile base.\nT = use \"std/typedactor\".\nP = Type (P F64 Int | Q Int).\nW a = Type (W a F64 F32 a).\n" +
  "echo parent me = case receiveRes me of\n    Ok v -> send parent (Ok v)\n  | Err why -> send parent (Err why).\n" +
  "main = T.withMailbox (fn self ->\n  me = T.address self;\n  child = spawn (echo me);\n  big = P (I64.toF64Bits (I64.truncN 1099511631872)) 7;\n" +
  "  ws = [W 1 (0.0 - 1.5) (F32.ofF64 0.25) 2, W 3 2.0e300 (F32.ofF64 (0.0 - 0.5)) 4];\n" +
  "  _ = send child (Ok (big, ws, [P 2.5 3, Q 4]));\n  case receiveRes self of\n    Ok (b, w2, xs) ->\n" +
  "      _ = print xs;\n      _ = print w2;\n      _ = print (b == big);\n      _ = print (w2 == ws);\n" +
  "      _ = print (P 0.0 1 == P (0.0 - 0.0) 1);\n      print (P (0.0 / 0.0) 1 == P (0.0 / 0.0) 1)\n  | Err why -> print why).\n".
refused = [("listfield","profile base.\nQ = Type (Q (List F64) Int).\nmain = print (Q [1.5, 2.5] 3).\n"),
  ("param","profile base.\nB a = Type (B a Int).\nmain = print (B 1.5 2).\n"),
  ("nested","profile base.\nQ = Type (Q (List F64) Int).\nR = Type (R Q).\nmain = print (R (Q [1.5] 3)).\n")].
nestedOk = "profile base.\nP = Type (P F64 Int).\nR = Type (R P Int).\nmain = print [R (P 1.5 2) 3].\n".
walkWant = "[P 2.5 3, Q 4]\n[W 1 (-1.5) 0.25 2, W 3 2e300 (-0.5) 4]\nTrue\nTrue\nTrue\nFalse\n".
quad s = parseInt (String.trim (String.replace ".quad" "" s)).
# the count word, then each row's raw, F32 and I64 masks, after the fpr_layout_raw label
rawRows : unsafe List String -> List Int.
rawRows ls = case ls of
  l :: rest -> if String.trim l == "fpr_layout_raw:" or String.trim l == "_fpr_layout_raw:" then (case rest of
      c :: more -> n = quad c; nth k = quad (List.fold (fn acc x -> x) "" (List.take k more));
        quad c :: List.concat (List.map (fn i -> [nth (5 * i + 3), nth (5 * i + 4), nth (5 * i + 5)]) (List.range 0 (n - 1)))
    | [] -> []) else rawRows rest
| [] -> [].
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-layout-raw";
  src = "{work}/raw.fpr"; asm = "{work}/raw.s"; exe = "{work}/raw";
  _ = H.writeFile src (unwrap (Utf8.encode fixture));
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix","--prelude={root}/core/prelude.fpr",src,asm] env 240000;
  _ = (if code == 0 then Unit else error "compile exit {code}\n{out}{err}");
  rows = rawRows (String.lines (readPath asm));
  _ = (if rows == [2, 1, 0, 0, 6, 4, 0] or rows == [2, 6, 4, 0, 1, 0, 0] then Unit else error "fpr_layout_raw rows: want count 2, P with raw mask 1 (no F32, no I64) and W with raw mask 6 (F32 mask 4), got {rows}");
  ProcessResult bcode bout berr = H.call ["{root}/fpr","build","-o",exe,src] (List.append env [("FPR_LAYOUT_CHECK","1"),("FPR_LAYOUT_REPORT","1")]) 240000;
  _ = (if bcode == 0 then Unit else error "build exit {bcode}\n{bout}{berr}");
  ProcessResult rcode rout rerr = H.call [exe] [] 60000;
  text = rout + rerr;
  _ = (if rcode == 0 and String.contains "15" text then Unit else error "run exit {rcode}, want 15:\n{text}");
  _ = (if String.contains "[layout] raw fields 1" text then Unit else error "the runtime never reported the raw mask of P:\n{text}");
  wsrc = "{work}/walk.fpr"; wexe = "{work}/walk";
  _ = H.writeFile wsrc (unwrap (Utf8.encode walk));
  ProcessResult wb wbo wbe = H.call ["{root}/fpr","build","-o",wexe,wsrc] env 240000;
  _ = (if wb == 0 then Unit else error "walk build exit {wb}\n{wbo}{wbe}");
  ProcessResult wcode wout werr = H.call [wexe] [] 60000;
  _ = (if wcode == 0 and wout == walkWant then Unit else error "walk: exit {wcode}, want:\n{walkWant}got:\n{wout}{werr}");
  bad = List.concat (List.map (fn c -> (name, text) = c; fsrc = "{work}/{name}.fpr";
      _ = H.writeFile fsrc (unwrap (Utf8.encode text));
      ProcessResult fc fo fe = H.call ["{root}/fpr","build","-o","{work}/{name}",fsrc] env 240000;
      if fc != 0 and String.contains "floats are raw bits" (fo + fe) then [] else ["{name} (exit {fc}): {fo}{fe}"]) refused);
  _ = (if bad == [] then Unit else error "print of a float outside a raw field not refused: {bad}");
  nsrc = "{work}/nestedok.fpr"; nexe = "{work}/nestedok";
  _ = H.writeFile nsrc (unwrap (Utf8.encode nestedOk));
  ProcessResult nb nbo nbe = H.call ["{root}/fpr","build","-o",nexe,nsrc] env 240000;
  _ = (if nb == 0 then Unit else error "nested-ok build exit {nb}\n{nbo}{nbe}");
  ProcessResult ncode nout nerr = H.call [nexe] [] 60000;
  if ncode == 0 and nout == "[R (P 1.5 2) 3]\n" then print "layout raw masks: rows {rows}, runtime mask 1, walkers PASS, print guard PASS"
  else error "nested-ok: exit {ncode}, want [R (P 1.5 2) 3], got:\n{nout}{nerr}".
>! main Unit.
