profile sol, effects.
B = use "../../sol/lib/build".
Ops = use "../../sol/lib/ops".
Board = use "build-tools".
Preset = use "preset".

SoftfloatConfig = Record { width : String, abi : String, out : String, target : String, cc : String }.
BuildEnv = Coeffect SoftfloatConfig.

revision = "a0c6494cdc11865811dec815d5c0049fba9d82a8".

prepare32 source target =
  _ = Ops.runCommand ["mkdir","-p",target];
  _ = Ops.runCommand ["cp","{source}/Makefile","{source}/platform.h","{target}/"];
  _ = Ops.runCommand ["sed","-i.bak","/^#define SOFTFLOAT_INTRINSIC_INT128 /d","{target}/platform.h"];
  Ops.runCommand ["rm","-f","{target}/platform.h.bak"].

fetchSource _ =
  cfg = get BuildEnv;
  _ = (if Ops.testPath "-d" "{cfg.out}/.git" then Unit else Ops.runCommand ["git","clone","https://github.com/ucb-bar/berkeley-softfloat-3.git",cfg.out]);
  if Ops.queryCommand ["git","-C",cfg.out,"rev-parse","HEAD"] == revision then Unit
  else Ops.runCommand ["git","-C",cfg.out,"checkout","--detach",revision].

prepareTarget _ =
  cfg = get BuildEnv;
  if cfg.width == "32" then prepare32 "{cfg.out}/build/Linux-RISCV64-GCC" cfg.target else Unit.

buildLibrary _ =
  cfg = get BuildEnv;
  _ = Ops.runCommand ["make","-C",cfg.target,"clean"];
  Ops.runCommand ["make","-C",cfg.target,"-j4","CC={cfg.cc}","MARCH=rv{cfg.width}im","MABI={cfg.abi}","MAKELIB=riscv64-unknown-elf-ar crs $@"].

# Each stage is its own statement, so `sol --resume` skips the ones that
# finished. The configuration statement runs again on every resume.
cfg = >! _ = Preset.apply Unit;
  width = B.setting "FPR_XLEN" "64";
  abi = Board.abi width;
  pwd = handle Ops.Process.run spec -> Ops.liveProcess spec in Ops.queryCommand ["pwd","-P"];
  out = B.setting "FPR_SOFTFLOAT_ROOT" "{pwd}/build/tangnano20k-softfloat";
  target = "{out}/build/Linux-RISCV{width}-GCC";
  cc = String.join " " (List.append ["riscv64-unknown-elf-gcc","-mcmodel=medany","-ffunction-sections","-fdata-sections","-ffreestanding","-fno-builtin"] (Board.libc Unit));
  { width = width, abi = abi, out = out, target = target, cc = cc }.

>! stage "Fetch SoftFloat" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.liveProcess spec in fetchSource Unit }
}.

>! stage "Prepare Target" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.liveProcess spec in prepareTarget Unit }
}.

>! stage "Build SoftFloat" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.streamProcess spec in buildLibrary Unit }
}.
