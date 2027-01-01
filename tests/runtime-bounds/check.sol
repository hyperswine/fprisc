# Run from the checkout after make fpr. Linker coverage depends on the local toolchain.
H = use "../sol-checks/helpers".
invoke args expected =
  ProcessResult code out err = H.call (List.append ["env","-u","FPR_HARTS","FPR_HOME={H.root Unit}"] args) [] 120000;
  if code == expected then out else error "{args}: exit {code}: {out}{err}".
build exe src flags = invoke (List.append ["./fpr","build",src,"-o",exe] flags) 0.
put path s = unwrap (H.writeFile path (unwrap (Utf8.encode s))).
check ok label = if ok then Unit else error label.
available name = ProcessResult code _ _ = H.call ["which",name] [] 5000; code == 0.
stack row = case String.words row of
  name :: size :: _ -> if name == ".stack" or name == ".trap_stack" or name == ".irq_stack" then [parseInt size] else []
| _ -> [].
sizes exe args expected =
  _ = invoke args 0;
  rows = String.lines (invoke ["riscv64-unknown-elf-size","-A",exe] 0);
  actual = List.concat (List.map stack rows);
  check (actual == expected) "{args} stack sizes {actual}".
link exe obj ld = if not (available ld) then Unit else
  opts = ["-T","machine/builtin/link.ld",obj,"-o",exe];
  sizes exe (ld :: opts) [65536,4096,65536] >>
  sizes exe (List.append [ld,"--defsym=FPR_MAIN_STACK_BYTES=32768","--defsym=FPR_TRAP_STACK_BYTES=8192","--defsym=FPR_IRQ_STACK_BYTES=16384"] opts) [32768,8192,16384] >>
  invoke (ld :: "--defsym=FPR_MAIN_STACK_BYTES=17" :: opts) 1 >>
  print "{ld} stack checks passed".
linkers tmp exe = if not (available "riscv64-unknown-elf-as") then print "skipping linker checks (no RISC-V assembler)" else
  obj = "{tmp}/boot.o";
  _ = put "{tmp}/boot.s" ".text\n.global _start\n_start: nop\n" >>
      invoke ["riscv64-unknown-elf-as","{tmp}/boot.s","-o",obj] 0;
  _ = List.map (link exe obj) ["riscv64-unknown-elf-ld","ld.lld"]; Unit.
maps args = check (String.contains "parallel maps agree" (invoke args 0)) "parallel maps {args}".
>! tmp = tempDir "runtime-bounds"; exe = "{tmp}/program";
  src = "tests/conformance/render-large.fpr";
  _ = build exe src [] >>
      check (invoke [exe] 0 == readPath "tests/conformance/render-large.expected") "nested render";
  code = readPath src; direct = "{tmp}/direct.fpr";
  _ = put direct (String.cat (String.slice code 0 (String.indexOf "  _ = print" code)) "  print pair.\n") >>
      build exe direct [];
  xs = String.join "" (List.map (fn i -> "x") (List.range 1 4096));
  _ = check (invoke [exe] 0 == "({xs}, 12345)\n") "direct render" >>
      build exe "tests/runtime-bounds/mailbox.fpr" [];
  online = parseInt (String.trim (invoke ["getconf","_NPROCESSORS_ONLN"] 0));
  _ = check (parseInt (String.trim (invoke [exe] 0)) == online) "online harts" >>
      check (parseInt (String.trim (invoke ["FPR_HARTS=1",exe] 0)) == 1) "one hart" >>
      build exe "tests/base/parmap.fpr" [];
  List.map (fn n -> maps ["FPR_HARTS={n}",exe]) [1,2,if online < 4 then online else 4] >>
  build exe "tests/base/pargrain.fpr" [] >>
  List.map (fn n -> check (String.contains "grain OK" (invoke ["FPR_HARTS={n}",exe] 0)) "grain {n}") [1,2,if online < 4 then online else 4] >>
  build exe "tests/base/parmap.fpr" ["--harts","1"] >>
  maps [exe] >>
  invoke ["FPR_HARTS=2",exe] 2 >>
  print "render, FIFO, boot-sized and fixed harts passed" >>
  linkers tmp exe.
