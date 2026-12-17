# The bounds of `fpr wcet` against the hdl library's own board model: every
# function of programs/measured.fpr runs on the RV32IMAC core with its SDRAM
# controller, timed by the core's mcycle, and no run may take longer than its
# bound. A second pass prices the program from a manifest with one clock too
# few per instruction; that pass must find runs over their bound, or the
# comparison could not have failed.
#
#   make wcet-board HDL=../hdl-at-the-pin       (docs/2026-12-12-FPR-WCET.md)
#
# It builds the model with yosys and c++, so it is run by hand and not in CI.
# HDL is a checkout of hyperswine/hdl at the commit below. HDL_FPR, YOSYS,
# YOSYS_CONFIG and CXX override the tools; WCET_BUILD is where the models are
# kept between runs (default build/wcet).
H = use "../sol-checks/helpers".
J = use "std/jsondoc".
L = use "std/list".
S = use "std/string".
pin = "c611f76".
cross = "riscv64-unknown-elf-".
# 0x80700000, where the times go, and 0x807FF000, where the model looks for the end
results = 2154823680.
doneAt = 2155868160.
repeats = 4.

# function, arguments, and the turns its loop then makes, counted by hand
cases : List (String, List Int, Int) .
cases =
  [("clampI",[0,10,5],0),("clampI",[0,10,-5],0),("clampI",[0,10,50],0),("polyI",[3,4],0),("polyI",[-1000,999],0),
   ("quotI",[17,5],0),("quotI",[-1000000,7],0),("quotI",[1073741823,-1],0),("mixI",[3,4,5],0),("mixI",[900,-20,31],0),("small",[999,999],0),
   ("same",[1,1],0),("same",[1,2],0),
   ("sumI",[0,7],0),("sumI",[-3,7],0),("sumI",[1,0],1),("sumI",[10,0],10),("sumI",[300,0],300),
   ("thirds",[-1,0],0),("thirds",[0,0],1),("thirds",[2,0],1),("thirds",[3,0],2),("thirds",[100,0],34),
   ("between",[0,0,0],0),("between",[0,1,0],1),("between",[0,8,0],4),("between",[-7,8,0],8),("between",[0,101,0],51),
   ("sumTo",[0,0],0),("sumTo",[50,0],0)].

run : List String -> String -> String .
run argv dir = case Proc.runNow (ProcessSpec argv dir [] "" 0) of
    Ok (ProcessResult 0 out _) -> out
  | Ok (ProcessResult code out err) -> error "exit {code}: {argv}\n{out}{err}"
  | Err why -> error "{argv}: {why}".
say : String -> String -> Unit .
say path s = _ = run ["rm","-f",path] ""; unwrap (H.writeFile path (unwrap (Utf8.encode s))).

larger a b = if a > b then a else b.
smaller a b = if a < b then a else b.

# ---- the board model, built from the pinned hdl checkout -------------------

boot = " .globl _start\n_start: li s0,0x80700000\n lw t4,0(s0)\n li t0,0x80000000\n jr t0\n".
model : String -> String -> String -> Int -> String .
model root hdl build mhz =
  dir = "{build}/{pin}-{mhz}"; sim = "{dir}/sim";
  if H.isFile sim then sim else
    (_ = print "building the {mhz} MHz board model";
     _ = run ["mkdir","-p",dir] "";
     _ = say "{dir}/boot.S" boot;
     _ = run ["{cross}gcc","-march=rv32im","-mabi=ilp32","-nostdlib","-Wl,-Ttext=0","boot.S","-o","boot.elf"] dir;
     _ = run ["{cross}objcopy","-O","binary","boot.elf","boot.bin"] dir;
     fpr = H.envOr "HDL_FPR" "fpr"; system = (if mhz == 54 then "system" else "system27");
     _ = say "{dir}/core.il" (run [fpr,"run","{hdl}/components/rv32imac/core.fpr"] dir);
     _ = say "{dir}/board.il" (run [fpr,"run","{hdl}/boards/tangnano20k/rv32imac/{system}.fpr"] dir);
     _ = run [H.envOr "YOSYS" "yosys","-Q","-q","-p","read_rtlil core.il; read_rtlil board.il; hierarchy -check -top system; check -assert; write_cxxrtl system.cc"] dir;
     data = String.trim (run [H.envOr "YOSYS_CONFIG" "yosys-config","--datdir"] dir);
     _ = run [H.envOr "CXX" "c++","-O2","-std=c++17","-DCLOCK_MHZ={mhz}","-I{data}/include/backends/cxxrtl/runtime","-I.","-I{hdl}/tests/rv32imac","{hdl}/tests/rv32imac/wcet_sim.cc","-o","sim.new"] dir;
     _ = run ["mv","sim.new","sim"] dir;
     sim).

# ---- the measuring program -------------------------------------------------

# A small Int n is the word 2n + 1. The window is an aligned csrr, a far
# call (auipc, jalr) and the csrr after it, all of 4 bytes. (.balign comes
# before norvc, under which the assembler cannot pad 2 bytes.)
harness : String .
harness = "{String.join "\n" ([" .text"," .globl fpr_board_main","fpr_board_main: addi sp,sp,-16"," sw ra,0(sp)"," sw s0,4(sp)"," sw s1,8(sp)"," sw s2,12(sp)"," li s0,{results}"]
  + List.concat (L.indexedMap window cases)
  + [" li t0,{doneAt}"," li t1,0x600DCAFE"," sw t1,0(t0)","1: j 1b"])}\n".
window i c = case c of (name, args, _) ->
  [" li s1,{repeats}","again{i}:"] + L.indexedMap (fn k a -> " li a{k},{2 * a + 1}") args
  + [" .balign 4"," .option push"," .option norvc"," .option norelax"," csrr s2,mcycle"," call fpr_fn_{name}"," csrr t0,mcycle"," .option pop",
     " sub t0,t0,s2"," sw t0,0(s0)"," addi s0,s0,4"," addi s1,s1,-1"," bnez s1,again{i}"].

# ---- bounds ----------------------------------------------------------------

number : List String -> J.Json -> Int .
number ks j = unwrap (J.num (unwrap (J.path ks j))).
# the one entry of a list of objects whose key k is this text
entry k want xs = case List.filter (fn x -> J.get k x == Ok (J.JStr want)) (unwrap (J.items xs)) of
    x :: _ -> x | [] -> error "no {k} {want}".
# The cost of one aligned 4-byte instruction in SDRAM, of a class with no data access.
aligned : J.Json -> String -> Int .
aligned manifest name = number ["aligned_32"] (entry "code" "sdram" (unwrap (J.get "cycles" (entry "name" name (unwrap (J.get "instruction_classes" manifest)))))).

# The least T with T = c + min(n, refreshes a window of T can meet) * stall.
settle : unsafe Int -> Int -> Int -> Int -> Int -> Int .
settle interval stall c n t =
  next = c + smaller n ((t + stall - 1 + interval - 1) / interval) * stall;
  if next == t then t else settle interval stall c n next.

# The window's bound: the function's own count before refresh, its turns, and
# the call and the second csrr around it.
bound : unsafe J.Json -> J.Json -> (String, List Int, Int) -> Int .
bound manifest report c = case c of (name, _, turns) ->
  f = entry "name" name (unwrap (J.get "functions" report));
  part key = (case J.get "before_refresh_per_turn" f of Ok p -> turns * number [key] p | Err _ -> 0) + number ["before_refresh",key] f;
  total = part "cycles" + aligned manifest "integer" + aligned manifest "jump" + aligned manifest "counter_read";
  settle (number ["dynamic_stalls","sdram_refresh","interval_cycles"] manifest) (number ["dynamic_stalls","sdram_refresh","max_stall_cycles"] manifest)
    total (part "stallable_transactions" + 3) total.

# One clock less for every instruction, everywhere the manifest says so: it
# still agrees with itself, so only the machine can show it wrong.
undercount : J.Json -> J.Json .
undercount m =
  less n = case n of J.JNum k -> J.JNum (k - 1) | other -> other;
  cut row = L.fold (fn r k -> J.set k (less (unwrap (J.get k r))) r) row ["compressed","aligned_32","unaligned_32"];
  class c = J.set "cycles" (J.JArr (List.map cut (unwrap (J.items (unwrap (J.get "cycles" c)))))) c;
  model = unwrap (J.get "cycle_model" m);
  J.set "cycle_model" (J.set "retire" (J.JNum 0) model) (J.set "instruction_classes" (J.JArr (List.map class (unwrap (J.items (unwrap (J.get "instruction_classes" m)))))) m).

# `fpr wcet`, whose status 3 says some bounds are conditional (the runs here
# keep to small Ints and no traps)
analyse : String -> String -> String -> String -> J.Json .
analyse root work manifest march =
  ProcessResult code out err = H.call ["{root}/fpr","wcet","--target-manifest={manifest}","--march={march}","--with={work}/harness.S","--image={work}/image.elf",
    "--json={work}/report.json","{root}/tests/wcet/programs/measured.fpr"] [("FPR_HOME",root)] 300000;
  _ = (if code == 0 or code == 3 then Unit else error "fpr wcet: exit {code}\n{out}{err}");
  # not readPath, which answers one snapshot for the whole statement
  unwrap (J.parse (run ["cat","{work}/report.json"] "")).

measure : String -> String -> List Int .
measure work sim =
  _ = run ["{cross}objcopy","-O","binary","{work}/image.elf","{work}/ram.bin"] "";
  out = run [sim,"{work}/ram.bin","{results}","{repeats * L.length cases}","{doneAt}"] "";
  List.concat (List.map (fn l -> case String.words l of "result" :: _ :: n :: _ -> [parseInt n] | _ -> []) (String.lines out)).

slowest : List Int -> Int -> Int .
slowest seen i = L.fold larger 0 (L.take repeats (L.drop (i * repeats) seen)).

# The runs over their bound, with a table of all of them when asked.
over : unsafe Bool -> J.Json -> J.Json -> List Int -> Int .
over table manifest report seen =
  row i c = (case c of (name, args, _) -> b = bound manifest report c; t = slowest seen i;
    _ = (if table then print "  {S.padRight 9 " " name}{S.padRight 18 " " (String.join " " (List.map (fn a -> "{a}") args))}{S.padLeft 8 " " "{t}"} of {S.padLeft 8 " " "{b}"}{if t > b then "  OVER" else ""}" else Unit);
    if t > b then 1 else 0);
  L.fold (fn a b -> a + b) 0 (L.indexedMap row cases).

check : unsafe String -> String -> String -> String -> Int -> String -> Int .
check root hdl build work mhz march =
  path = "{root}/tests/wcet/manifests/rv32imac-{mhz}mhz.json"; text = readPath path;
  _ = (if text == readPath "{hdl}/boards/tangnano20k/rv32imac/wcet/rv32imac-{mhz}mhz.json" then Unit else error "{path} is not the pinned checkout's");
  manifest = unwrap (J.parse text); sim = model root hdl build mhz;
  report = analyse root work path march; seen = measure work sim;
  _ = (if L.length seen == repeats * L.length cases and List.all (fn n -> n > 0) seen then Unit else error "the model returned {L.length seen} results");
  _ = print "{mhz} MHz, {march}: slowest of {repeats} runs, and the bound";
  bad = over True manifest report seen;
  _ = (if bad == 0 then Unit else error "wcet-board: {bad} runs over their bound at {mhz} MHz, {march}");
  wrong = undercount manifest; _ = say "{work}/undercount.json" (J.render wrong);
  short = analyse root work "{work}/undercount.json" march;
  _ = (if J.get "image_blake3" short == J.get "image_blake3" report then Unit else error "the two analyses are of different images");
  caught = over False wrong short seen;
  _ = (if caught > 0 then Unit else error "wcet-board: a manifest one clock short per instruction passed at {mhz} MHz, {march}");
  _ = print "  one clock short per instruction: {caught} of {L.length cases} over, as it must be";
  L.length cases.

>! root = H.root Unit; work = tempDir "fpr-wcet-board"; build = H.envOr "WCET_BUILD" "{root}/build/wcet";
   hdl = (case H.envOr "HDL" "" of "" -> error "set HDL to a checkout of hyperswine/hdl at {pin}" | d -> String.trim (run ["realpath",d] ""));
   head = String.trim (run ["git","-C",hdl,"rev-parse","HEAD"] ""); changed = run ["git","-C",hdl,"status","--porcelain","--untracked-files=no"] "";
   _ = (if String.startsWith pin head and changed == "" then Unit else error "{hdl} is at {head}{if changed == "" then "" else ", with changes"}; the manifests are from {pin}");
   _ = say "{work}/harness.S" harness;
   ran = L.fold (fn a (mhz, march) -> a + check root hdl build work mhz march) 0 [(27,"rv32im_zicsr"),(27,"rv32imc_zicsr"),(54,"rv32im_zicsr"),(54,"rv32imc_zicsr")];
   print "wcet-board: {ran} cases within their bounds: PASS".
