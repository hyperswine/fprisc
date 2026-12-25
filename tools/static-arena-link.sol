# Controlled RV64 link recipe for a fresh static activation or a finite sequence.
F = use "toolchain-files".
J = use "std/jsondoc".
D = use "../sol/lib/digest".
runtime = ["machine/builtin/heap.c","machine/builtin/arc.c","machine/virt/memshim.c"].
flags = ["-march=rv64imc_zicsr","-mabi=lp64","-mcmodel=medany","-msmall-data-limit=0","-O2","-ffreestanding","-fno-builtin",
  "-fno-stack-protector","-nostdlib","-nostartfiles","-ffunction-sections","-fdata-sections","-DFPR_BUILTIN","-DFPR_BUILTIN_OWNED"].
hash path = unwrap (D.sha256File (F.canonical path)).
inventory inputs = J.JObj (List.map (fn p -> (p,J.JStr (hash p))) inputs).
runTool root argv =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec argv root [] "" 240000));
  if code != 0 then error "controlled build/execution failed:\n{out}{err}" else out + err.
compilerInputs asm =
  manifest = "{asm}.units";
  bytes = F.readFileBytes manifest;
  units = String.lines (unwrap (Utf8.decode bytes));
  (units,J.set manifest (J.JStr (Hex.encode (Sha256.bytes bytes))) (inventory (asm :: units))).
link root out sequence =
  asm = "{out}/callback.s";
  (units,compiled) = compilerInputs asm;
  start = "{out}/start.S"; script = "{out}/link.ld";
  native = "{out}/caller.c" :: List.map (fn p -> "{root}/{p}") runtime;
  inputs = [start,asm] + units + native;
  before = J.JObj (unwrap (J.fields compiled) + unwrap (J.fields (inventory (script :: start :: native))));
  tracked = List.map (fn pair -> (path,_) = pair; path) (unwrap (J.fields before));
  # The sequence dispatcher must remain visible to the direct-call stack proof.
  opts = if sequence then List.append flags ["-fno-jump-tables"] else flags;
  driver = ["riscv64-unknown-elf-gcc","-ffixed-x27"];
  command = List.concat [driver,opts,["-Wl,--gc-sections","-Iruntime","-Imachine/builtin","-T",script],inputs,["-lgcc","-o","{out}/image.elf"]];
  _ = runTool root command;
  if inventory tracked != before then error "link inputs changed during admission" else
    info = List.append driver ["--version"];
    version = String.lines (runTool root info) ! 0;
    J.JObj [("flags",J.JArr (List.map J.JStr opts)),("inputs",before),("toolchain",J.JStr version),
            ("commands",J.JArr (List.map (fn argv -> J.JArr (List.map J.JStr argv)) [command,info]))].
>! case args Unit of
    root :: out :: "compile" :: source :: limit :: exports ->
      argv = List.concat [["{root}/fpr","compile","--system=bare-metal","--profile=builtin","--lib"],
        List.map (fn symbol -> "--export={symbol}") exports,["--heap-budget={limit}",source,"{out}/callback.s"]];
      _ = runTool root argv;
      (_,inputs) = compilerInputs "{out}/callback.s";
      evidence = unwrap (J.parse (F.readText "{out}/callback.s.heap.json"));
      print (J.render (J.JObj [("command",J.JArr (List.map J.JStr argv)),("evidence",evidence),
        ("inputs",inputs),("assembly_sha256",unwrap (J.get "{out}/callback.s" inputs))]))
  | [root,out,"execute"] ->
      argv = ["qemu-system-riscv64","-machine","virt","-smp","1","-m","128M","-nographic","-bios","none","-kernel","{out}/image.elf"];
      output = runTool root argv;
      print (J.render (J.JObj [("command",J.JArr (List.map J.JStr argv)),("output",J.JStr output)]))
  | [root,out,"single"] -> print (J.render (link root out False))
  | [root,out,"sequence"] -> print (J.render (link root out True))
  | _ -> error "expected ROOT BUILD_DIR compile SOURCE LIMIT EXPORT... | single | sequence | execute".
