# Build the ESP32-P4 bare-metal image: the FP-RISC guest, runtime and C support,
# linked for RAM loading or for the flash bench, then elf2image. The Sol port of
# build.sh.
#
#   fpr sol machine/builtin/esp32p4/baremetal/build.sol [--dry-run] [BUILD]
#
# BUILD defaults to build/p4-baremetal; the output is BUILD/selfcheck.bin.
# --dry-run prints every command, one per line as `(DIR) ARGV`, instead of
# running it: the build runs its commands through the `Cmd` effect, and the
# entry chooses the handler.
# Environment: CC (default riscv32-esp-elf-gcc), ESPTOOL (default esptool.py,
# from ESP-IDF's export.sh; see check.sol), P4_SOURCE (the Builtin program,
# default the ESP32-C3 self-check), P4_BLE_SAMPLE=1 (build ble_sample.fpr with
# heap statistics), P4_FLASH_CHECK=1 (link for the flash bench; the program
# defaults to flash_sample.fpr), and FPRISC_ROOT (default: the repository
# holding the current directory).
unsafe sol, effects.
C = use "check".

# Every command of the build. The handler decides what running means.
Cmd = Effect { run : String -> List String -> Unit }.

# an absolute path with "." and ".." resolved lexically, as `cd DIR && pwd` spells it
logical path = parts = String.split 47 (C.absolute path);
  kept = List.fold (fn acc part -> if part == "" or part == "." then acc
      else if part == ".." then (case acc of [] -> [] | p :: rest -> rest) else part :: acc) [] parts;
  "/" + String.join "/" (List.rev kept).
isDirectory path = ProcessResult code o e = unwrap (Proc.runNow (ProcessSpec ["test", "-d", path] "" [] "" 0)); code == 0.
# the source file with its directory made absolute (the directory must exist)
absoluteSource path =
  slash = List.fold (fn acc i -> if String.at path i == 47 then i else acc) (0 - 1) (C.upto (String.len path));
  dir = (if slash < 0 then "." else if slash == 0 then "/" else String.slice path 0 slash);
  base = String.slice path (slash + 1) (String.len path);
  if not (isDirectory dir) then C.die 1 "cd: {dir}: No such file or directory" else
  real = logical dir;
  if real == "/" then "/{base}" else "{real}/{base}".

# the real handler: each command in its directory; a failure ends the build
# with its status
runCommand dir argv = status = unwrap (Proc.streamNow (ProcessSpec argv dir [] "" 0));
  if status == 0 then Unit else C.die status "build.sol: {argv ! 0} exited {status}".
# the --dry-run handler
showCommand dir argv = print "({dir}) {String.join " " argv}".

Config = Record { root : String, here : String, build : String, cc : String, mode : String, heapStats : List String }.
# the settings of this build, provided once by `build`; `compile` and `build`
# need no contract: theirs (Conf and Cmd) is inferred and met by `entry`
Conf = Coeffect Config.

compile source object extra = c = get Conf; perform Cmd.run c.build (List.concat [
  [c.cc, "-march=rv32imc_zicsr", "-mabi=ilp32", "-Os", "-ffreestanding",
   "-ffunction-sections", "-fdata-sections", "-ffixed-x27", "-msmall-data-limit=0", "-mno-relax",
   "-DFPR_BUILTIN", "-DFPR_NHARTS=1", "-DP4_FLASH_CHECK={c.mode}"], c.heapStats,
  ["-I{c.root}/machine/builtin/esp32c3/main", "-I{c.root}/machine/builtin/esp32c3/baremetal/radio",
   "-I{c.root}/runtime", "-I{c.root}/machine/builtin"],
  extra, ["-c", source, "-o", object]]).

build : unsafe String -> Unit .
build buildArg =
  root = C.findRoot Unit;
  here = "{root}/{C.here}";
  ble = C.setting "P4_BLE_SAMPLE" "0" == "1";
  mode = C.setting "P4_FLASH_CHECK" "0";
  chosen = C.setting "P4_SOURCE" "";
  source0 = (if mode == "1" then (if chosen == "" then "{here}/flash_sample.fpr" else chosen)
    else if ble then "{here}/ble_sample.fpr"
    else if chosen == "" then "{root}/machine/builtin/esp32c3/examples/selfcheck.fpr" else chosen);
  layout = (if mode == "1" then "{here}/flash.ld" else "{here}/ram.ld");
  source = absoluteSource source0;
  cc = C.setting "CC" "riscv32-esp-elf-gcc";
  _ = perform Cmd.run "" ["mkdir", "-p", buildArg];
  dir = logical buildArg;
  c = { root = root, here = here, build = dir, cc = cc, mode = mode, heapStats = (if ble then ["-DFPR_BUILTIN_HEAP_STATS"] else []) };
  with c as Conf in {
  _ = perform Cmd.run dir ["cmake", "-Dfpr={root}/fpr", "-Dsource={source}", "-Dcc={cc}", "-Dguest={dir}/guest.o",
                   "-P", "{root}/machine/builtin/esp32c3/main/compile.cmake"];
  _ = List.map (fn job -> (src, obj, extra) = job; compile src obj extra) [
        ("{here}/start.S", "start.o", []), ("{here}/console.c", "console.o", []),
        ("{here}/sdio_probe.c", "sdio_probe.o", []), ("{here}/ble.c", "ble.o", []),
        ("{root}/machine/builtin/esp32c3/baremetal/radio/hci.c", "hci.o", []),
        ("{here}/clock.c", "clock.o", []), ("{here}/gpio.c", "gpio.o", []),
        ("{root}/machine/builtin/esp32/ledc.c", "ledc.o", ["-DFPR_LEDC_P4"]),
        ("{here}/interrupt.c", "interrupt.o", []), ("{root}/machine/builtin/esp32c3/main/memory.c", "memory.o", []),
        ("{root}/machine/builtin/unsafe.c", "unsafe.o", []), ("{root}/runtime/runtime.c", "runtime.o", []),
        ("{root}/runtime/i32.c", "i32.o", []), ("{root}/machine/builtin/heap.c", "heap.o", []),
        ("{root}/machine/virt/memshim.c", "memshim.o", [])];
  flashLink = (if mode != "1" then [] else
    _ = List.map (fn job -> (src, obj) = job; compile src obj []) [
          ("{here}/flash.c", "flash.o"), ("{here}/flash_boot.c", "flash_boot.o"),
          ("{root}/machine/builtin/esp32c3/main/log.c", "log.o"), ("{here}/journal_api.c", "journal_api.o")];
    ["-T", "{here}/flash_rom.ld", "flash.o", "flash_boot.o", "log.o", "journal_api.o"]);
  _ = perform Cmd.run dir (List.concat [[cc, "-march=rv32imc", "-mabi=ilp32", "-nostdlib", "-T", layout,
        "-Wl,--gc-sections,--no-relax,-Map=selfcheck.map",
        "start.o", "console.o", "sdio_probe.o", "ble.o", "hci.o", "clock.o", "gpio.o", "ledc.o", "interrupt.o",
        "memory.o", "unsafe.o", "runtime.o", "i32.o", "heap.o", "memshim.o", "guest.o"],
        flashLink, ["-lgcc", "-o", "selfcheck.elf"]]);
  perform Cmd.run dir (List.concat [C.esptoolCommand Unit, ["--chip", "esp32p4", "elf2image", "--flash_size", "32MB", "-o", "selfcheck.bin", "selfcheck.elf"]])
  }.

entry : unsafe Unit -> Unit .
entry u = a = args Unit;
  rest = List.filter (fn x -> x != "--dry-run") a;
  out = (if List.len rest > 0 and rest ! 0 != "" then rest ! 0 else "build/p4-baremetal");
  if List.has "--dry-run" a
    then handle Cmd.run dir argv -> showCommand dir argv in { build out }
    else handle Cmd.run dir argv -> runCommand dir argv in { build out }.

>! entry Unit.
