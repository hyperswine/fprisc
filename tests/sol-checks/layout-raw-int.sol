# Intent: a constructor field declared with a bounded refined Int holds the
# integer itself (Int amendment A10.3), and nothing a program can see changes.
#
# Entry point: main. It checks three things.
#   - The layout table: the third mask names exactly the fields whose bounds
#     fit the small range. A half-bounded field, a field one past the range and
#     a plain Int field stay ordinary values.
#   - Behaviour: negative values, the two ends of the range and arithmetic that
#     leaves it; copies to another hart, shared and fused sends, in-place
#     rebuilds, constructors as functions, printing and ==. The Wide values
#     sweep 2^31-spaced even numbers over 0x7e00.., where a Linux heap lies, so
#     a walker that took the word for a pointer would read or change the heap.
#     The program runs once as compiled and once with every assumption kept as
#     a test (FPR_ASSUME_CHECK=1), with the same answer.
#   - The gain: arithmetic on two 0..100 fields has no big-integer path left.
# The types live in a module of their own, so the refinement is found when it
# is declared outside the unit that builds and reads the fields.
H = use "helpers".
types = "profile base.\n" +
  "Small = Refine (n : Int | n >= -1000 and n <= 1000).\n" +
  "Pct = Refine (n : Int | n >= 0 and n <= 100).\n" +
  "Wide = Refine (n : Int | n >= 0 and n <= 281474976710656).\n" +
  "Full = Refine (n : Int | n >= -4611686018427387904 and n <= 4611686018427387903).\n" +
  "Over = Refine (n : Int | n >= 0 and n <= 4611686018427387904).\n" +
  "Pos = Refine (n : Int | n > 0).\n" +
  "Cell = Type (Cell Wide Small | Edge Full | Big Over | Half Pos | Three Small Wide String | Four Small String Wide Small | Mixed String Small I64 F64 Int | Stop).\n" +
  "Mix = Type (Mix Pct Pct).\n".
prog = "profile base.\n" +
  "A = use \"std/typedactor\".\n" +
  "T = use \"./types\".\n" +
  "sweep : unsafe Int -> List T.Cell -> List T.Cell.\n" +
  "sweep k acc = if k == 0 then acc else sweep (k - 1) (T.Cell (138538465099776 + k * 2147483648) (0 - k) :: acc).\n" +
  "total : unsafe List T.Cell -> Int -> Int -> (Int, Int).\n" +
  "total xs a b = case xs of\n" +
  "    T.Cell w s :: rest -> total rest (a + w) (b + s)\n" +
  "  | _ :: rest -> total rest a b\n" +
  "  | [] -> (a, b).\n" +
  "incr : unsafe List T.Cell -> List T.Cell.\n" +
  "incr xs = case xs of\n" +
  "    T.Cell w s :: rest -> T.Cell (if w < 281474976710656 then w + 1 else w) (if s < 1000 then s + 1 else s) :: incr rest\n" +
  "  | x :: rest -> x :: incr rest\n" +
  "  | [] -> [].\n" +
  "echo : unsafe Self (Actor (List T.Cell), List T.Cell) -> a.\n" +
  "echo me = case receive me of\n" +
  "    (who, xs) -> _ = send who (incr xs); echo me.\n" +
  "sharer : unsafe Self (Actor (Int, Int), List T.Cell) -> a.\n" +
  "sharer me =\n" +
  "  m = receive me;\n" +
  "  (who, xs) = m;\n" +
  "  (a, b) = total xs 0 0;\n" +
  "  _ = send who (a, b);\n" +
  "  _ = drop m;\n" +
  "  sharer me.\n" +
  "# one message a constructor, so each send can build its cell in the mailbox\n" +
  "adder : unsafe Actor Int -> Int -> Self T.Cell -> a.\n" +
  "adder who sum me = case receive me of\n" +
  "    T.Cell w s -> adder who (sum + w + s) me\n" +
  "  | T.Edge n -> adder who (sum + n) me\n" +
  "  | T.Three s w t -> adder who (sum + s * w + String.len t) me\n" +
  "  | T.Four s t w u -> adder who (sum + s + w + u + String.len t) me\n" +
  "  | _ -> _ = send who sum; adder who 0 me.\n" +
  "quad : T.Cell -> Int.\n" +
  "quad c = case c of T.Edge n -> n * 4 | T.Cell w s -> w * w * s | T.Big n -> n * 2 | T.Half n -> n | _ -> 0.\n" +
  "name : T.Cell -> String.\n" +
  "name c = case c of T.Cell 0 3 -> \"both\" | T.Cell 0 _ -> \"first\" | T.Cell _ s -> \"s=\{s}\" | _ -> \"other\".\n" +
  "part : T.Mix -> Int.\n" +
  "part m = case m of T.Mix a b -> a * 3 + b.\n" +
  "# main's mailbox takes one type of message: another is heard in an actor of its own\n" +
  "own f = case A.aside (A.current Unit) f of Ok r -> r | Err why -> error why.\n" +
  "main : unsafe Unit -> Unit.\n" +
  "main u = A.withMailbox (fn self ->\n" +
  "  me = A.address self;\n" +
  "  far = spawnOn (Sys.harts Unit - 1) echo;\n" +
  "  arc = spawnOn (Sys.harts Unit - 1) sharer;\n" +
  "  xs = sweep 1000 [T.Stop];\n" +
  "  _ = send far (me, xs);\n" +
  "  ys = receiveFrom self far;\n" +
  "  _ = print (total xs 0 0);\n" +
  "  _ = print (total ys 0 0);\n" +
  "  _ = print (incr xs == ys, xs == ys);\n" +
  "  _ = print (List.take 2 ys);\n" +
  "  shared = own (fn totals -> _ = sendFrozen arc (A.address totals, ys); receiveFrom totals arc);\n" +
  "  _ = print shared;\n" +
  "  summed = own (fn sums ->\n" +
  "    add = spawnOn (Sys.harts Unit - 1) (adder (A.address sums) 0);\n" +
  "    _ = send add (T.Cell 281474976710656 (-1000));\n" +
  "    _ = send add (T.Edge (-4611686018427387904));\n" +
  "    _ = send add (T.Three (-7) 281474976710656 \"abc\");\n" +
  "    _ = send add (T.Four 1 \"wxyz\" 2 (-3));\n" +
  "    _ = send add T.Stop;\n" +
  "    receiveFrom sums add);\n" +
  "  _ = print summed;\n" +
  "  edges = [T.Edge (-4611686018427387904), T.Edge 4611686018427387903, T.Edge (-1), T.Big 4611686018427387904, T.Half 9000000000000000000000, T.Cell 281474976710656 (-1000)];\n" +
  "  _ = print edges;\n" +
  "  _ = print (List.map quad edges);\n" +
  "  _ = print (T.Mixed \"m\" (-5) (I64.truncN (-5)) (-5.5) (-5));\n" +
  "  _ = print (T.Mixed \"m\" (-5) (I64.truncN (-5)) (-5.5) (-5) == T.Mixed \"m\" (-5) (I64.truncN (-5)) (-5.5) (-5), T.Edge 1 == T.Edge 2, T.Edge (-1) == T.Edge (-1));\n" +
  "  _ = print (List.map (T.Cell 5) [1, 2, 3]);\n" +
  "  _ = print (List.map T.Edge [7, (-7)]);\n" +
  "  _ = print (List.map name [T.Cell 0 3, T.Cell 0 4, T.Cell 9 (-8), T.Stop]);\n" +
  "  print (part (T.Mix 100 100), part (T.Mix 0 7))).\n".
want = "(139613280665600000, -500500)\n(139613280665601000, -499500)\n(True, False)\n" +
  "[Cell 138540612583425 0, Cell 138542760067073 (-1)]\n" +
  "(139613280665601000, -499500)\n" +
  "-4613374868287652833\n" +
  "[Edge (-4611686018427387904), Edge 4611686018427387903, Edge (-1), Big 4611686018427387904, Half 9000000000000000000000, Cell 281474976710656 (-1000)]\n" +
  "[-18446744073709551616, 18446744073709551612, -4, 9223372036854775808, 9000000000000000000000, -79228162514264337593543950336000]\n" +
  "Mixed m (-5) (-5) (-5.5) (-5)\n(True, False, True)\n" +
  "[Cell 5 1, Cell 5 2, Cell 5 3]\n[Edge 7, Edge (-7)]\n" +
  "[both, first, s=-8, other]\n(400, 7)\n".
quad s = parseInt (String.trim (String.replace ".quad" "" s)).
isLabel : String -> String -> Bool.
isLabel name l = String.trim l == name + ":" or String.trim l == "_" + name + ":".
rawTable : unsafe List String -> List Int.
rawTable ls = case ls of
  l :: rest -> if isLabel "fpr_layout_raw" l then (case rest of
      c :: more -> List.map quad (List.take (5 * quad c) more)
    | [] -> []) else rawTable rest
| [] -> [].
# the masks of the rows, without the type ids: (variant, raw, F32, integer)
masks : unsafe List Int -> List (Int, Int, Int, Int).
masks xs = case xs of
  _ :: v :: raw :: f32 :: ints :: rest -> (v, raw, f32, ints) :: masks rest
| _ -> [].
firstWord : String -> String.
firstWord s = case String.words s of w :: _ -> w | [] -> s.
isStart : String -> Bool.
isStart l = String.startsWith "# fn " l.
# the lines of every function whose name contains `part`, which has clones
codeOf : unsafe String -> Bool -> List String -> List String.
codeOf part inside ls = case ls of
  l :: rest -> if isStart l then codeOf part (String.contains part (firstWord (String.replace "# fn " "" l))) rest
    else if inside then l :: codeOf part inside rest else codeOf part inside rest
| [] -> [].
expected = [(0, 3, 0, 3), (1, 1, 0, 1), (4, 3, 0, 3), (5, 13, 0, 13), (6, 14, 0, 6)].
check : unsafe Unit -> Unit.
check u = root = H.root Unit; work = tempDir "fpr-layout-raw-int";
  src = "{work}/main.fpr";
  _ = H.writeFile "{work}/types.fpr" (unwrap (Utf8.encode types)) >>
      H.writeFile src (unwrap (Utf8.encode prog));
  env = fn mode -> [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache-{mode}"),("GHCRTS","")];
  modes = [("plain", []), ("checked", [("FPR_ASSUME_CHECK","1")])];
  asm = "{work}/main.s";
  build = fn m -> (mode, extra) = m; ("build-{mode}", ["{root}/fpr","build","-o","{work}/{mode}",src], root, List.append extra (env mode), 240000);
  built = H.parallel 3 (("asm", ["{root}/fpr","compile","--system=posix","--quiet",src,asm], root, env "asm", 240000) :: List.map build modes);
  _ = List.map (fn r -> (label, code, out, err) = r; if code == 0 then Unit else error "{label}: exit {code}\n{out}{err}") built;
  lines = String.lines (readPath asm);
  rows = masks (rawTable lines);
  missing = List.filter (fn m -> List.filter (fn r -> r == m) rows == []) ((0, 3, 0, 3) :: expected);
  half = List.filter (fn r -> (v, _, _, _) = r; v == 2 or v == 3) rows;
  _ = (if missing == [] and half == [] and List.len rows == 6 then Unit
       else error "fpr_layout_raw: want rows {expected} for Cell and (0, 3, 0, 3) for Mix, got {rows}");
  code = codeOf "part" False lines;
  slow = List.filter (fn l -> String.contains "prim_fn__x2" l or String.contains "mcslow" l) code;
  _ = (if code != [] then Unit else error "found no code for part");
  _ = (if slow == [] then Unit else error "arithmetic on 0..100 fields still has a big-integer path:\n{String.join "\n" slow}");
  ran = H.parallel 2 (List.map (fn m -> (mode, _) = m; (mode, ["{work}/{mode}"], root, [], 60000)) modes);
  _ = List.map (fn r -> (mode, code, out, err) = r;
    if code == 0 and out == want then Unit else error "{mode} run: exit {code}, want:\n{want}got:\n{out}{err}") ran;
  print "layout raw Int fields: {List.len rows} rows, cross-hart copy, share, fused sends, reuse, range ends, print and == in both modes; no big-integer path PASS".
>! check Unit.
