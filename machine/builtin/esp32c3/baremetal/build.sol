# Build an ESP32-C3 bare-metal image: the FP-RISC guest, runtime and C support,
# linked for RAM loading or for the flash bootloader, then elf2image.
#
#   fpr sol machine/builtin/esp32c3/baremetal/build.sol [BUILD [EXAMPLE [MODE [SOURCE]]]]
#
# BUILD defaults to build/c3-baremetal, EXAMPLE to selfcheck (also button, journal,
# journal-cut, endurance, ble, wifi, wifi-sta, coex, servo, app), MODE to ram (or
# flash). SOURCE is the Builtin program for app (required) and ble (default
# examples/ble.fpr). The output is BUILD/EXAMPLE.bin (EXAMPLE-flash.bin for flash).
#
# Environment: CC (default riscv32-esp-elf-gcc), ESPTOOL (default esptool.py,
# esptool 4.x: `uv tool install "esptool<5"`), FPRISC_ROOT (default: the repository holding the current
# directory), and for the radio examples C3_RADIO_SYS and C3_RADIO_REF (the pinned
# esp-wifi-sys and esp-hal checkouts, radio/archives.json).
A = use "radio/audit".
BT = use "radio/generate_bt".
FTM = use "radio/generate_ftm".
WIFI = use "radio/generate_wifi".

usageFail message = A.die 2 message.

# an absolute path with "." and ".." resolved lexically, as `cd DIR && pwd` spells it
logical path = parts = String.split 47 (A.absolute path);
  kept = List.fold (fn acc part -> if part == "" or part == "." then acc
      else if part == ".." then (case acc of [] -> [] | p :: rest -> rest) else part :: acc) [] parts;
  "/" + String.join "/" (List.rev kept).
isDirectory path = ProcessResult code _ _ = unwrap (Proc.runNow (ProcessSpec ["test","-d",path] "" [] "" 0)); code == 0.
directory path = if isDirectory path then logical path else usageFail "cd: {path}: No such file or directory".
# a file argument: its directory must exist; the file is named in it
fileIn path = parent = A.parentDir path; base = List.last (String.split 47 path);
  "{directory parent}/{base}".
required name message = case unwrap (Env.get name) of
    EnvText value -> if value == "" then A.die 1 "{name}: {message}" else value
  | EnvMissing -> A.die 1 "{name}: {message}".

# each command in the build directory; a failure ends the build with its status
inBuild dir argv = status = unwrap (Proc.streamNow (ProcessSpec argv dir [] "" 0));
  if status == 0 then Unit else A.die status "build.sol: {argv ! 0} exited {status}".

Config = Record { root : String, here : String, build : String, cc : String, radio : String }.
compileWith c source object extra = inBuild c.build (List.concat [
  [c.cc, "-march=rv32imc_zicsr", "-mabi=ilp32", "-Os", "-ffreestanding", "-ffunction-sections",
   "-fdata-sections", "-ffixed-x27", "-msmall-data-limit=0", "-mno-relax",
   "-DFPR_BUILTIN", "-DFPR_NHARTS=1", "-I{c.root}/runtime", "-I{c.root}/machine/builtin"],
  extra, ["-c", source, "-o", object]]).
# compile radio/NAME.c for each name; answers the objects
radioObjects c names extra = List.map (fn name -> _ = compileWith c "{c.here}/radio/{name}.c" "{name}.o" extra; "{name}.o") names.
libraries c names = List.map (fn name -> "{c.radio}/esp-wifi-sys-esp32c3/libs/lib{name}.a") names.
phyData = "#define C3_PHY_INIT_DATA_IMPLEMENTATION\n#include \"ble_config.h\"\n".

sourceFor root here example source =
  if example == "selfcheck" then "{root}/machine/builtin/esp32c3/examples/selfcheck.fpr"
  else if example == "journal" or example == "journal-cut" then "{root}/machine/builtin/esp32c3/examples/journal.fpr"
  else if example == "endurance" then "{root}/machine/builtin/esp32c3/examples/endurance.fpr"
  else if example == "wifi" then "{here}/radio/wifi.fpr"
  else if example == "wifi-sta" or example == "coex" then "{here}/radio/wifi_sta.fpr"
  else if example == "ble" then fileIn (if source == "" then "{here}/../examples/ble.fpr" else source)
  else if example == "button" then "{here}/button.fpr"
  else if example == "servo" then "{root}/machine/builtin/esp32/examples/servo.fpr"
  else if example == "app" then (if source == "" then A.die 1 "build.sol: Provide a Builtin source file for app mode" else fileIn source)
  else usageFail "Expected selfcheck, button, journal, journal-cut, endurance, ble, wifi, wifi-sta, coex, servo, or app".

isRadio example = List.has example ["ble","wifi","wifi-sta","coex"].

# the BLE controller configuration, ROM scripts and PHY data in the build directory
bleConfig c reference =
  (rom, header) = BT.generate (A.radioDir c.root) c.radio reference;
  writeNow "{c.build}/ble_rom.ld" rom >>
  writeNow "{c.build}/ble_config.h" (header + "\n") >>
  writeNow "{c.build}/phy_data.c" phyData >>
  compileWith c "{c.build}/phy_data.c" "phy_data.o" [].

# (linker script, objects and libraries after guest.o) for each kind of example
journalLink c example first =
  _ = compileWith c "{c.here}/flash.c" "flash.o" (if example == "journal-cut" then ["-DC3_TEST_CUT"] else []) >>
      compileWith c "{c.here}/flash_region.c" "flash_region.o" [] >>
      compileWith c "{c.here}/file_unavailable.c" "file_unavailable.o" [] >>
      compileWith c "{c.here}/../main/log.c" "log.o" [] >>
      compileWith c "{c.here}/../main/flash_log.c" "flash_log.o" ["-DFPR_C3_BAREMETAL", "-DFPR_RAW_JOURNAL"];
  ("{c.here}/ram.ld", List.append first ["flash.o","flash_region.o","file_unavailable.o","log.o","flash_log.o","-T","{c.here}/flash_rom.ld"]).
bleLink c reference first =
  _ = bleConfig c reference;
  objects = radioObjects c ["ble","ble_hw","radio_phy","alloc","lib_support","hci","task","os_queue","task_clock","btdm_services","btdm_irq"] ["-I{c.build}"];
  _ = compileWith c "{c.here}/radio/task_switch.S" "task_switch.o" [];
  ("{c.here}/radio/ble.ld", List.concat [first, objects, ["phy_data.o","task_switch.o","-T","ble_rom.ld","-Wl,--start-group"],
    libraries c ["btdm_app","btbb","phy","coexist","printf"], ["-lm","-lc","-Wl,--end-group"]]).
wifiFlags example dir = if example == "coex" then ["-I{dir}","-DC3_WIFI_STATION","-DC3_COEX"]
  else if example == "wifi-sta" then ["-I{dir}","-DC3_WIFI_STATION"] else ["-I{dir}"].
wifiLink : unsafe Config -> String -> String -> List String -> (String, List String) .
wifiLink c example reference first =
  _ = bleConfig c reference >>
      writeNow "{c.build}/wifi_ftm.c" (FTM.ftm reference + "\n") >>
      compileWith c "{c.build}/wifi_ftm.c" "wifi_ftm.o" [] >>
      A.verifyPackage (A.radioDir c.root) c.radio >>
      writeNow "{c.build}/wifi_config.h" (WIFI.header (WIFI.bindingsOf c.radio) + "\n");
  core = radioObjects c ["wifi_hw","radio_phy","wifi_single","wifi_services","wifi_irq","wifi_lib","station_lib","lib_support","task","os_queue","task_clock","btdm_services","event_group","os_timer"] ["-I{c.build}","-DC3_RADIO_QUEUE_BYTES=2048"];
  station = (if example == "wifi" then [] else radioObjects c ["net_probe","wifi_probe","station_config"] ["-I{c.build}"]);
  coex = (if example == "coex" then radioObjects c ["ble","ble_hw","hci","btdm_irq","coex"] ["-I{c.build}","-DC3_COEX"] else []);
  _ = compileWith c "{c.here}/radio/wifi.c" "wifi.o" (wifiFlags example c.build) >>
      compileWith c "{c.here}/radio/alloc.c" "alloc.o" ["-DC3_RADIO_ARENA_BYTES=65536"] >>
      compileWith c "{c.here}/radio/task_switch.S" "task_switch.o" [];
  ("{c.here}/radio/wifi.ld", List.concat [first, core, station, coex, ["wifi.o","alloc.o","phy_data.o","wifi_ftm.o","task_switch.o","-T","ble_rom.ld","-Wl,--start-group"],
    libraries c ["core","espnow","mesh","net80211","pp","wpa_supplicant","phy","coexist","printf","regulatory"],
    (if example == "coex" then libraries c ["btdm_app","btbb"] else []), ["-lm","-lc","-lnosys","-Wl,--end-group"]]).
exampleLink : unsafe Config -> String -> String -> List String -> (String, List String) .
exampleLink c example reference first =
  if List.has example ["journal","journal-cut","endurance"] then journalLink c example first
  else if example == "ble" then bleLink c reference first
  else if List.has example ["wifi","wifi-sta","coex"] then wifiLink c example reference first
  else ("{c.here}/ram.ld", first).
bootFlags c example mode = quoted = "-DC3_EXAMPLE=\"{example}\"";
  if mode != "flash" then [] else
  _ = compileWith c "{c.here}/flash_boot.c" "flash_boot.o" [quoted];
  ["-DC3_FLASH_BOOT", quoted, "-DFPR_BUILTIN_HEAP_STATS"].

build : unsafe String -> String -> String -> String -> Unit .
build buildArg example mode sourceArg =
  root = A.findRoot Unit;
  here = "{root}/machine/builtin/esp32c3/baremetal";
  source = sourceFor root here example sourceArg;
  output = (if mode == "ram" then example else if mode == "flash" then "{example}-flash" else usageFail "Expected ram or flash");
  _ = (if mode == "ram" and List.has example ["journal","journal-cut","endurance","ble","wifi","wifi-sta","coex"]
       then usageFail "The selected application requires flash boot." else Unit);
  radio = (if isRadio example then directory (required "C3_RADIO_SYS" "Set C3_RADIO_SYS to the pinned esp-wifi-sys checkout") else "");
  reference = (if isRadio example then directory (required "C3_RADIO_REF" "Set C3_RADIO_REF to the pinned esp-hal checkout") else "");
  cc = A.setting "CC" "riscv32-esp-elf-gcc";
  _ = inBuild "" ["mkdir", "-p", buildArg];
  dir = logical buildArg;
  c = { root = root, here = here, build = dir, cc = cc, radio = radio };
  _ = inBuild dir ["cmake", "-Dfpr={root}/fpr", "-Dsource={source}", "-Dcc={cc}", "-Dguest={dir}/guest.o",
                   "-P", "{root}/machine/builtin/esp32c3/main/compile.cmake"];
  boot = bootFlags c example mode;
  _ = compileWith c "{here}/start.S" "start.o" boot >>
      compileWith c "{here}/console.c" "console.o" boot;
  (layout, link) = exampleLink c example reference (if mode == "flash" then ["flash_boot.o"] else []);
  _ = List.map (fn job -> (src, obj, extra) = job; compileWith c src obj extra) [
        ("{here}/gpio.c", "gpio.o", []), ("{root}/machine/builtin/esp32/ledc.c", "ledc.o", []),
        ("{here}/clock.c", "clock.o", []), ("{here}/interrupt.c", "interrupt.o", []),
        ("{here}/../main/memory.c", "memory.o", []), ("{root}/machine/builtin/unsafe.c", "unsafe.o", []),
        ("{root}/runtime/runtime.c", "runtime.o", []), ("{root}/runtime/i32.c", "i32.o", []),
        ("{root}/machine/builtin/heap.c", "heap.o", ["-DFPR_BUILTIN_HEAP_STATS"]), ("{root}/machine/virt/memshim.c", "memshim.o", [])];
  _ = inBuild dir (List.concat [[cc, "-march=rv32imc", "-mabi=ilp32", "-nostdlib", "-T", layout,
        "-Wl,--gc-sections,--no-relax,-Map={output}.map",
        "start.o","console.o","gpio.o","ledc.o","clock.o","interrupt.o","memory.o","unsafe.o","runtime.o","i32.o","heap.o","memshim.o","guest.o"],
        link, ["-lgcc", "-o", "{output}.elf"]]);
  flashArgs = (if isRadio example then ["--flash_mode","dio","--flash_size","4MB"] else []);
  inBuild dir (List.concat [[A.setting "ESPTOOL" "esptool.py", "--chip", "esp32c3", "elf2image"], flashArgs, ["-o", "{output}.bin", "{output}.elf"]]).

entry : unsafe Unit -> Unit .
entry u = a = args Unit;
  arg i fallback = if List.len a > i and a ! i != "" then a ! i else fallback;
  build (arg 0 "build/c3-baremetal") (arg 1 "selfcheck") (arg 2 "ram") (arg 3 "").

>! entry Unit.
