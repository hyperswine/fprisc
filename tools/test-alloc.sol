# Intent: execute one compiler-emitted 12-byte allocation at hot and cold sites
# and verify the retained fast path, slow-call count, and region accounting.
A = use "rv32-alloc/alloc".
B = use "sol/lib/build".
M = use "std/sortedmap".
J = use "std/jsondoc".

# The fast path ends before the refill label. Inspect that short prefix
# before looking for its join label in the remainder of a large unit.
sampleSite : String -> (sites : List A.Site | measure sites) -> String .
sampleSite src sites = case sites of
    [] -> ""
  | A.Site lo hi cost label :: rest ->
    fast = String.slice src lo hi;
    if String.contains "addi a0, a0, 32" fast then
      tail = String.slice src hi (String.len src);
      endLabel = String.slice label 0 (String.len label - 7) + "_bumped:\n";
      stop = String.indexOf endLabel tail;
      _ = A.check (stop >= 0) "missing {endLabel}";
      block = String.slice src lo (hi + stop + String.len endLabel);
      if String.contains "mv a0, t3" block and String.contains "li t3, 12" block then block else sampleSite src rest
    else sampleSite src rest.
sample : (sources : List String | measure sources) -> String .
sample sources = case sources of
    [] -> error "need an RV32 12-byte allocation with a0 result"
  | src :: rest -> block = sampleSite src (A.sites src); if block == "" then sample rest else block.
checked argv =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec argv "" [] "" 30000));
  if code == 0 then out else error "exit {code}: {argv}\n{err}{out}".
trial work expected traceOptions =
  elf = "{work}/trial.elf";
  _ = checked ["riscv64-unknown-elf-gcc","-march=rv32imac","-mabi=ilp32","-nostdlib",
    "-Wl,-Ttext=0x80000000,--defsym=EXPECTED={expected}","{work}/selected{expected}/main.s","-o",elf];
  checked (["qemu-system-riscv32","-M","virt","-m","8M","-bios","none","-nographic","-kernel",elf] + traceOptions).
kept costs hits budget = (keep,_,_) = A.select costs hits budget; M.keys keep.
test source plugin =
  _ = A.check (kept [120,120] [1,100] 120 == [1] and kept [120,120] [1,100] 119 == [] and kept [1] [0] 100 == []) "allocation selection";
  _ = A.check (kept [100,100] [2,2] 100 == [0]) "equal scores must keep the earlier site";
  work = tempDir "rv32-alloc-test"; asm = "{work}/trial.s";
  block = sample (A.sources source);
  template = readPath "tests/rv32/alloc-budget.s.in";
  _ = A.writeText asm (String.replace "@COLD@" (String.replace ".Ltir_" ".Lcold_" block) (String.replace "@HOT@" block template));
  _ = A.main [asm,"{work}/selected21"];
  pluginPath = B.query ["realpath",plugin];
  _ = trial work 21 ["-plugin","{pluginPath},o={work}/trace,s=80000000,n=100000"];
  _ = A.main [asm,"{work}/selected1","--budget","120","--elf","{work}/trial.elf","--trace","{work}/trace"];
  doc = unwrap (J.parse (A.readText "{work}/selected1/profile.json"));
  _ = A.check (unwrap (J.get "hits" doc |>? J.items) == [J.JNum 20,J.JNum 1]) "unexpected training counts";
  _ = trial work 1 [];
  _ = A.main [asm,"{work}/replay","--budget","120","--profile","{work}/selected1/profile.json"];
  _ = checked ["cmp","{work}/selected1/main.s","{work}/replay/main.s"];
  print "RV32 allocation budget: hot and cold paths, accounting, and replay passed".
>! case args Unit of [source,plugin] -> test source plugin
  | _ -> error "usage: sol tools/test-alloc.sol MAIN.s TRACE-PLUGIN".
