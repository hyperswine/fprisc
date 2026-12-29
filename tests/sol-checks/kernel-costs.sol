# Intent: correct code is not yet good code. The loops of
# tests/cases/kernel_costs.fpr are small enough to say what each should cost,
# and here each is counted: the instructions it executes and the heap it takes
# on RV64 and RV32, under QEMU's instruction clock, and the length of its code
# for ARM64 and x86-64. Nothing is timed, so a number is the same in every run.
#
# Three things are held. A loop that only says the plain sum in a nicer way costs
# what the plain one does and takes nothing from the heap. And no loop costs more
# than tests/kernel_costs.tsv has for it. And one more use of a function that is
# written out again for each function it is given adds no more code than the
# table has. After a change that is meant to move
# one, or that makes one cheaper, write the table again and commit it with the
# change: FPR_KERNEL_RECORD=1 sol tests/sol-checks/kernel-costs.sol
#
# Needs riscv64-unknown-elf-gcc and both QEMU system emulators. Under CI they
# must be there; elsewhere the check says it was skipped.
H = use "helpers".
have tool = ProcessResult code _ _ = H.call ["sh","-c","command -v {tool}"] [] 5000; code == 0.
widths = ["64","32"].
arches = ["a64","x64"].
kernels = ["plain","folded","called","paired","wrapped","closed","recorded","proved","handled","there","piped","built","matched",
  "word32","word64","float","scanned","indexed","written","helped","direct","maybeLoop","capList","capShape","capWord","masked","divide"].
# Alternative spellings of the plain sum on both word widths.
nicer = ["folded","called","paired","wrapped","closed","recorded","proved","handled"].
columns = ["rv64","rv32","a64","x64","heap64","heap32"].
# programs that differ in one more use
grown = [("start", "Hm.size (start 3)"),
  ("insertWith", "Hm.size (Hm.insertWith (fn a b -> a + b) 3 4 (start 3))"),
  ("insertWith-again", "Hm.size (Hm.insertWith (fn a b -> a * b) 5 6 (Hm.insertWith (fn a b -> a + b) 3 4 (start 3)))"),
  ("codec", "String.len (W.pickle W.Fast @Row.codec \{n = 1, s = \"a\"})"),
  ("codec-again", "String.len (W.pickle W.Fast @Row.codec \{n = 1, s = \"a\"}) + String.len (W.pickle W.Fast @Row.codec \{n = 2, s = \"b\"})")].
# what each one adds, and to which
added = [("insertWith", "start"), ("insertWith-again", "insertWith"), ("codec-again", "codec")].
grownText body = "profile base.\nHm = use \"std/map\".\nOrd = use \"std/order\".\nW = use \"std/wire\".\nRow = Record \{ n : Int, s : String }.\nstart : Int -> Hm.Map Int Int .\nstart n = Hm.insert n 1 (Hm.empty (fn k -> k) Ord.int).\nmain = print ({body}).\n".
instructions text = List.len (List.filter (fn l -> String.startsWith "    " l and not (String.startsWith "." (String.trim l)) and not (String.startsWith "#" (String.trim l))) (String.lines text)).
lookup what key rows = case List.filter (fn (k, _) -> k == key) rows of (_, v) :: _ -> v | [] -> error "kernel-costs: no {key} in {what}".
# "plain 10000 253000 0" is a kernel, its steps, its instructions and its bytes
ran bits text = List.concat (List.map (fn l -> case String.words l of
    [name, steps, count, bytes] -> if List.has name kernels then [(name, (parseInt count, parseInt bytes))] else []
  | _ -> []) (String.lines text)).
# a function's own instructions, between its two marks in the assembly
length arch text name =
  from = String.indexOf "# fn {name} (arity" text;
  upto = String.indexOf "# native-insns-v1: {name} " text;
  if from < 0 or upto < from then error "kernel-costs: {arch} has no function {name}" else
    instructions (String.slice text from upto).
growing root work env (name, body) = _ = H.writeFile "{work}/{name}.fpr" (unwrap (Utf8.encode (grownText body)));
  (name, ["{root}/fpr","compile","--system=posix","--target=a64","{work}/{name}.fpr","{work}/{name}.s"], root, env, 600000).
measured : unsafe String -> String -> (List (String, List Int), List (String, List Int)).
measured root work =
  sol = H.envOr "FPR_CHECK_SOL" "sol";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  source = "{root}/tests/cases/kernel_costs.fpr";
  image bits = ("rv{bits}", ["make","-s","-C",root,"-o","fpr","bare-metal","XLEN={bits}","HARTS=1","FPRC={root}/fpr","SOL={sol}",
    "PROG={source}","BUILD={work}/rv{bits}","IMAGE={work}/rv{bits}.elf","EXTRA_RT=tests/baremetal/instructions.c"], root, env, 600000);
  code arch = (arch, ["{root}/fpr","compile","--system=posix","--target={arch}",source,"{work}/{arch}.s"], root, env, 600000);
  broken = List.filter (fn (_, c, _, _) -> c != 0) (H.parallel 4 (List.map image widths + List.map code arches + List.map (growing root work env) grown));
  _ = (case broken of [] -> Unit | (what, c, out, err) :: _ -> error "kernel-costs: {what}: exit {c}\n{out}{err}");
  runs = H.parallel 2 (List.map (fn bits -> (bits, ["qemu-system-riscv{bits}","-accel","tcg,thread=single","-icount","shift=0,sleep=off","-machine","virt","-smp","1","-m","256M",
    "-nographic","-bios","none","-kernel","{work}/rv{bits}.elf"], root, [], 120000)) widths);
  boards = List.map (fn (bits, _, out, err) -> rows = ran bits (String.replace "\r" "" out);
    if List.len rows == List.len kernels and String.contains "[fpr] main =>" out then (bits, rows) else error "kernel-costs: rv{bits} did not finish\n{out}{err}") runs;
  texts = List.map (fn arch -> (arch, readPath "{work}/{arch}.s")) arches;
  sizes = List.map (fn (name, _) -> (name, instructions (readPath "{work}/{name}.s"))) grown;
  (List.map (fn name ->
    (i64, b64) = lookup "rv64" name (lookup "boards" "64" boards);
    (i32, b32) = lookup "rv32" name (lookup "boards" "32" boards);
    (name, [i64, i32, length "a64" (lookup "code" "a64" texts) name, length "x64" (lookup "code" "x64" texts) name, b64, b32])) kernels,
   List.map (fn (more, less) -> (more, [lookup "sizes" more sizes - lookup "sizes" less sizes])) added).
row (name, ns) = String.join "\t" (name :: List.map (fn n -> "{n}") ns).
header = String.join "\t" ("kernel" :: columns).
table path = List.concat (List.map (fn l -> case String.split 9 l of
    "kernel" :: _ -> []
  | name :: ns -> if String.startsWith "#" name or ns == [] then [] else [(name, List.map parseInt ns)]
  | [] -> []) (String.lines (readPath path))).
# How much more is too much: the C the loops call into is compiled here, so the
# executed counts, and the long functions, have some play; a loop's code has the
# four instructions of docs/ASM-PROBES.md; bytes have none.
over column now base = if column == "a64" or column == "x64" then now >= base + 4
  else if String.startsWith "heap" column then now > base
  else now * 100 > base * 105 + 10000.
under column now base = if column == "a64" or column == "x64" then now + 4 <= base else now * 100 < base * 90 - 10000.
compared columns base (name, now) = was = lookup "tests/kernel_costs.tsv" name base;
  List.map (fn ((column, n), b) -> (name, column, n, b)) (List.zip (List.zip columns now) was).
say (name, column, n, b) = "{name} {column}: {n}, the table has {b}".
main : unsafe Unit -> Unit.
# Right association must keep both levels in source order, including
# empty chunks. This runs on the same preamble as the benchmark driver.
main u =
  if List.concat [] != [] or List.concat [[],[1,2],[],[3],[]] != [1,2,3]
     or List.concat [[[1],[]],[],[[2,3]]] != [[1],[],[2,3]]
  then error "List.concat order" else
  root = H.root Unit; work = tempDir "fpr-kernel-costs"; path = "{root}/tests/kernel_costs.tsv";
  (now, adds) = measured root work;
  at name i = (lookup "the run" name now) ! i;
  # one instruction a step is what the clock and the register choice can move
  dear = List.concat (List.map (fn name -> List.concat (List.map (fn (i, bits) ->
      if at name i > at "plain" i + 11000 or at name (i + 4) > at "plain" (i + 4) + 100 then
        ["{name} is the plain sum said another way, but on rv{bits} takes {at name i} instructions and {at name (i + 4)} bytes against {at "plain" i} and {at "plain" (i + 4)}"] else [])
    [(0, "64"), (1, "32")])) nicer);
  _ = (if dear == [] then Unit else error "kernel-costs:\n{String.join "\n" dear}");
  if H.envOr "FPR_KERNEL_RECORD" "0" == "1" then
    notes = List.filter (fn l -> String.startsWith "#" l) (String.lines (readPath path));
    writeNow path (String.join "\n" (notes + [header] + List.map row now + List.map row adds) + "\n");
    print "kernel-costs: wrote {path}"
  else
    base = table path;
    cells = List.concat (List.map (compared columns base) now + List.map (compared ["added"] base) adds);
    more = List.filter (fn (_, c, n, b) -> over c n b) cells;
    less = List.filter (fn (_, c, n, b) -> under c n b) cells;
    _ = List.map (fn c -> print "cheaper than its record: {say c}") less;
    if more == [] then print "kernel-costs: {List.len now} loops on 4 machines, {List.len nicer} ways to say the plain sum that cost nothing, {List.len adds} repeated uses: PASS"
    else error "kernel-costs: dearer than tests/kernel_costs.tsv\n{String.join "\n" (List.map say more)}".
>! tools = ["riscv64-unknown-elf-gcc","qemu-system-riscv64","qemu-system-riscv32"];
   lacking = List.filter (fn t -> not (have t)) tools;
   if lacking == [] then main Unit else
   if H.envOr "CI" "" != "" then error "kernel-costs: CI has no {lacking}" else print "kernel-costs: skipped, no {lacking}".
