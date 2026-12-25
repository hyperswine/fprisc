profile sol, effects.
B = use "../../sol/lib/build".
Ops = use "../../sol/lib/ops".
Board = use "build-tools".
Preset = use "preset".
ISA = use "isa".
Artifact = use "artifact".

BoardConfig = Record {
  width : String,
  abi : String,
  prog : String,
  out : String,
  clock : String,
  rvc : String,
  isa : String,
  soft : String,
  uart : List String,
  diagnostic : List String
}.

BuildEnv = Coeffect BoardConfig.

switch key yes = case B.setting key "0" of
  "0" -> [] | "1" -> yes | _ -> error "{key} must be 0 or 1".

inputs width argv =
  defaultProg = if width == "32" then "tests/tangnano20k_rv32_host.fpr" else "tests/tangnano20k_base.fpr";
  defaultOut = "{B.query ["pwd","-P"]}/build/tangnano20k-base";
  case argv of [] -> (defaultProg,defaultOut)
  | [prog] -> (prog,defaultOut) | [prog,out] -> (prog,out)
  | _ -> error "usage: sol machine/tangnano20k/build.sol [PROGRAM [OUT]]".

sources = ["machine/tangnano20k/crt0.S","machine/tangnano20k/base.c","machine/tangnano20k/sd_hal.c","machine/tangnano20k/pin76_hal.c",
  "machine/tangnano20k/unsupported.c","machine/builtin/heap.c","runtime/runtime.c","machine/builtin/unsafe.c",
  "machine/builtin/tangnano20k/machine.c","runtime/i32.c","runtime/bits.c","runtime/vec.c",
  "runtime/mod.c","machine/virt/memshim.c"].

compileBase : Unit -> Unit | coeffect BuildEnv | effect Ops.Process.
compileBase Unit =
  cfg = get BuildEnv;
  _ = Ops.runCommand ["mkdir","-p",cfg.out];
  _ = Ops.runCommand ["rm","-f","{cfg.out}/build-manifest.json"];
  Ops.runCommandEnv [("FPR_NO_F64_INLINE","1")] ["./fpr","compile","--system=bare-metal","--profile=base","--target=rv{cfg.width}","--prelude=core/prelude.fpr",cfg.prog,"{cfg.out}/base.s"].

linkBase : Unit -> Unit | coeffect BuildEnv | effect Ops.Process, IO.
linkBase Unit =
  cfg = get BuildEnv;
  assembly = "{cfg.out}/base.s";
  elf = "{cfg.out}/base.elf";
  archive = "{cfg.soft}/build/Linux-RISCV{cfg.width}-GCC/softfloat.a";
  _ = (if Ops.testPath "-f" archive then Unit else error "SoftFloat missing: run FPR_XLEN={cfg.width} sol machine/tangnano20k/build-softfloat.sol");
  units = List.filter (fn p -> p != "") (String.lines (readPath "{assembly}.units"));
  support = if cfg.width == "32" then ["-lgcc"] else [];
  Ops.runCommand (List.concat [["riscv64-unknown-elf-gcc","-march=rv{cfg.width}{cfg.isa}_zicsr_zifencei","-mabi={cfg.abi}","-mcmodel=medany","-ffixed-x27","-Os"],Board.libc Unit,
    ["-ffreestanding","-nostdlib","-nostartfiles","-fno-builtin","-DFPR_NHARTS=1","-DFPR_BUILTIN"],cfg.uart,cfg.diagnostic,
    ["-DFPR_SIMPLE_RISC","-DFPR_CPU_MHZ={cfg.clock}","-DFPR_BUILTIN_HEAP_MAX_BYTES=8388608","-ffunction-sections","-fdata-sections",
     "-Wl,--gc-sections","-Wl,--no-warn-rwx-segments","-I","runtime","-I","machine/builtin","-T","machine/tangnano20k/link.ld"],
    sources,["-I{cfg.soft}/source/include","machine/tangnano20k/softfloat.c",assembly],units,[archive],support,["-o",elf]]).

packageBase : Unit -> Unit | coeffect BuildEnv | effect Ops.Process, IO.
packageBase Unit =
  cfg = get BuildEnv;
  elf = "{cfg.out}/base.elf";
  _ = ISA.check elf cfg.width (cfg.rvc == "1");
  _ = Ops.runCommand ["riscv64-unknown-elf-objcopy","-O","binary",elf,"{cfg.out}/base.bin"];
  _ = Ops.runCommand ["riscv64-unknown-elf-size",elf];
  Artifact.manifest (B.query ["pwd","-P"]) cfg.prog cfg.out cfg.width cfg.rvc cfg.clock cfg.soft.

# Each stage is its own statement, so `sol --resume` skips the ones that
# finished. The configuration statement runs again on every resume.
cfg = >! _ = Preset.apply Unit;
  width = B.setting "FPR_XLEN" "64";
  abi = Board.abi width;
  (prog,out) = inputs width (args Unit);
  clock = B.setting "FPR_CPU_MHZ" "27";
  compressed = switch "FPR_RVC" ["--compressed"];
  rvc = if compressed == [] then "0" else "1";
  isa = if rvc == "0" then "im" else "imc";
  _ = (if or (B.setting "FPR_GC" "0" != "0") (B.setting "FPR_GC_STRESS" "" != "") then error "FPR_GC was removed: the Base heap reclaims by compiler-placed regions" else Unit);
  uart = switch "FPR_QEMU" ["-DFPR_TANGNANO_QEMU"];
  diagnostic = switch "FPR_HEAP_REPORT" ["-DFPR_HEAP_REPORT","-DFPR_BUILTIN_HEAP_STATS"];
  soft = B.setting "FPR_SOFTFLOAT_ROOT" "{B.query ["pwd","-P"]}/build/tangnano20k-softfloat";
  { width = width, abi = abi, prog = prog, out = out, clock = clock, rvc = rvc, isa = isa, soft = soft, uart = uart, diagnostic = diagnostic }.

>! stage "Compile" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.streamProcess spec in compileBase Unit }
}.

>! stage "Link" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.streamProcess spec in linkBase Unit }
}.

>! stage "Package" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.streamProcess spec in packageBase Unit }
}.
