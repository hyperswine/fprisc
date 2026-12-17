# Scripts ported to effects and coeffects (docs/2026-12-03-EFFECTS-SCRIPT-PORTS.md):
# the RV64 compressed decoder is checked pure, the ESP32-P4 build runs as a
# dry run through its Cmd handler (no toolchain), and toolchain-elf's library
# checks run on a fixture tree through their Host effect (no readelf).
profile sol, effects.
H = use "helpers".
Elf = use "../../tools/toolchain-elf".
must what ok detail = if ok then Unit else error "effects-scripts: {what}\n{detail}".
runIn root dir env argv = unwrap (Proc.runNow (ProcessSpec argv dir (List.append [("FPR_HOME",root),("FPRISC_ROOT",root)] env) "" 300000)).

# ---- the fixture tree for toolchain-elf -------------------------------------
# "/fx/bin/../lib" is "/fx/lib": ".." resolved lexically, as realpath would
norm p = parts = String.split 47 p;
  kept = List.fold (fn acc part -> if part == "" or part == "." then acc
      else if part == ".." then (case acc of [] -> [] | q :: rest -> rest) else part :: acc) [] parts;
  "/" + String.join "/" (List.rev kept).
fxFiles = ["bin/fpr", "lib/libgmp.so.10", "share/doc.txt"].
fxIsFile p = List.has p (List.map (fn f -> "/fx/{f}") fxFiles).
fxIsDir p = List.has p ["/fx", "/fx/bin", "/fx/lib", "/opt/brew/lib"].
dyn kind value = " 0x0000000000000001 ({kind})  [{value}]".
# readelf -d, objdump -T and od for the fixture; `runpath` and `extra` vary per case
fxTool runpath extra argv = case argv of
    ["od", _, _, _, path] -> if String.endsWith ".txt" path then "23 21 2f 62" else "7f 45 4c 46"
  | ["readelf", "-d", "/fx/bin/fpr"] -> String.join "\n" (List.append [dyn "NEEDED" "libgmp.so.10", dyn "NEEDED" "libc.so.6", dyn "RUNPATH" runpath] (List.map (dyn "NEEDED") extra))
  | ["readelf", "-d", "/fx/lib/libgmp.so.10"] -> String.join "\n" [dyn "NEEDED" "libc.so.6", dyn "RUNPATH" "$ORIGIN"]
  | ["objdump", "-T", "/fx/bin/fpr"] -> "0000 DF *UND* 0000 (GLIBC_2.34) pthread_create\n0000 DF *UND* 0000 (GLIBC_2.17) memcpy"
  | ["objdump", "-T", _] -> "0000 DF *UND* 0000 (GLIBC_2.2.5) free"
  | _ -> error "fixture: unexpected tool {argv}".
# answer toolchain-elf's Host effect from the fixture
onFixture : String -> List String -> (Unit -> a | effect Elf.Host) -> a .
onFixture runpath extra k = handle Elf.Host.tool argv -> fxTool runpath extra argv
  | Elf.Host.isFile p -> fxIsFile (norm p)
  | Elf.Host.isDir p -> fxIsDir (norm p)
  | Elf.Host.canonical p -> norm p
  | Elf.Host.files p -> fxFiles
  in { k Unit }.
issuesIn runpath extra = onFixture runpath extra (fn u -> Elf.issuesOn "/fx").
floorIn u = onFixture "$ORIGIN/../lib" [] (fn v -> Elf.glibcFloorOn "/fx").

>! root = H.root Unit; work = tempDir "fpr-effects-scripts";
  # 1. the decoder is checked pure
  ProcessResult c1 o1 e1 = runIn root root [] ["{root}/fpr", "sol", "--requirements", "tools/riscv-compressed.sol"];
  _ = must "riscv-compressed: expand is checked pure" (c1 == 0 and String.contains "expand | pure" o1) "exit {c1}\n{o1}{e1}";
  # 2. the ESP32-P4 build as a dry run: every command, nothing run
  ProcessResult c2 o2 e2 = runIn root root [] ["{root}/fpr", "sol", "machine/builtin/esp32p4/baremetal/build.sol", "--dry-run", "{work}/p4"];
  lines2 = String.lines (String.trim o2);
  _ = must "esp32p4 dry run: 19 commands" (c2 == 0 and List.len lines2 == 19) "exit {c2}\n{o2}{e2}";
  _ = must "esp32p4 dry run: mkdir first, esptool last" (String.startsWith "() mkdir -p" (lines2 ! 0) and String.contains "elf2image" (lines2 ! 18)) o2;
  _ = must "esp32p4 dry run: nothing created" (not (exists "{work}/p4")) "{work}/p4 exists";
  ProcessResult c3 o3 e3 = runIn root root [("P4_FLASH_CHECK","1")] ["{root}/fpr", "sol", "machine/builtin/esp32p4/baremetal/build.sol", "--dry-run", "{work}/p4"];
  _ = must "esp32p4 flash dry run: 23 commands" (c3 == 0 and List.len (String.lines (String.trim o3)) == 23) "exit {c3}\n{o3}{e3}";
  # 3. toolchain-elf on a fixture tree
  good = issuesIn "$ORIGIN/../lib" [];
  _ = must "toolchain-elf: a self-contained tree has no issues" (good == []) (String.join "\n" good);
  bad = issuesIn "/opt/brew/lib" ["libfoo.so.1"];
  _ = must "toolchain-elf: an outside runpath and a missing library are found"
    (bad == ["bin/fpr: runpath /opt/brew/lib is outside the toolchain",
             "bin/fpr loads libgmp.so.10: not a system library and not inside the toolchain",
             "bin/fpr loads libfoo.so.1: not a system library and not inside the toolchain"]) (String.join "\n" bad);
  floor = floorIn Unit;
  _ = must "toolchain-elf: glibc floor is the newest version needed" (floor == "2.34") floor;
  print "effects_scripts: pure decoder, esp32p4 dry run, toolchain-elf on a fixture: PASS".
