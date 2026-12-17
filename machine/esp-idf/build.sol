# Run from the FP-RISC checkout with the ESP-IDF vendor environment configured.
profile sol, effects.
B = use "../../sol/lib/build".
Ops = use "../../sol/lib/ops".

EspConfig = Record { root : String, prog : String, out : String, gen : String }.
BuildEnv = Coeffect EspConfig.

idfVersion : String -> String | effect Ops.Process.
idfVersion dir =
  ProcessResult status tag _ = unwrap (perform Ops.Process.run (ProcessSpec ["git","describe","--tags"] dir [] "" 0));
  case (status,String.split 46 (String.trim tag)) of
    (0,major :: minor :: _) -> if String.startsWith "v" major then "{String.sub major 1 (String.len major)}.{minor}" else String.trim tag
  | _ -> "5.3".

compileFailure : String -> Int -> Unit | effect Ops.Process.
compileFailure out code =
  _ = Ops.runCommand ["tail","-20","{out}/compile.log"];
  error "ESP compiler exited {code}".

compile : Unit -> Unit | coeffect BuildEnv | effect Ops.Process.
compile _ =
  cfg = get BuildEnv;
  # Redirect both descriptors to the same log, including output on failure.
  argv = ["sh","-c","log=$1; shift; exec \"$@\" >\"$log\" 2>&1","fpr-compile","{cfg.out}/compile.log",
          "./fprc","--system=posix","--host=esp-idf","--prelude=core/prelude.fpr",cfg.prog,"{cfg.gen}/prog.s"];
  ProcessResult code _ _ = unwrap (perform Ops.Process.run (ProcessSpec argv "" [("LC_ALL","C.UTF-8")] "" 0));
  if code == 0 then Unit else compileFailure cfg.out code.

cleanGen : Unit -> Unit | coeffect BuildEnv | effect Ops.Process, IO.
cleanGen _ =
  cfg = get BuildEnv;
  # One command, and no listing read by this script: a listing taken here and
  # then changed by the removals is a conflict when the stage commits, which
  # failed every second build into the same directory.
  Ops.runCommand ["sh","-c","mkdir -p \"$1\" && rm -f \"$1\"/*.s","fpr-clean",cfg.gen].

copyUnits : Unit -> Unit | coeffect BuildEnv | effect Ops.Process, IO.
copyUnits _ =
  cfg = get BuildEnv;
  units = List.filter (fn path -> path != "") (String.lines (readPath "{cfg.gen}/prog.s.units"));
  List.each (fn path -> Ops.runCommand ["cp",path,cfg.gen]) units.

buildIdf : String -> Unit | coeffect BuildEnv | effect Ops.Process, IO.
buildIdf version =
  cfg = get BuildEnv;
  Ops.runCommandEnv [("FPR_GEN_DIR",cfg.gen),("ESP_IDF_VERSION",version)]
    ["idf.py","-C","{cfg.root}/machine/esp-idf/project","-B","{cfg.out}/idf","-DSDKCONFIG={cfg.out}/sdkconfig",
     "-DFPR_ESP_DEBUG={B.setting "FPR_ESP_DEBUG" "0"}","-DFPR_ESP_IO_SMOKE={B.setting "FPR_ESP_IO_SMOKE" "0"}",
     "-DFPR_ESP_STACK_GUARD={B.setting "FPR_ESP_STACK_GUARD" "0"}","build"].

config : String -> String -> EspConfig.
config prog out =
  root = handle Ops.Process.run spec -> Ops.liveProcess spec in Ops.queryCommand ["pwd","-P"];
  { root = root, prog = prog, out = out, gen = "{out}/gen" }.

# Each stage is its own statement, so `sol --resume` skips the ones that
# finished. The configuration statement runs again on every resume.
cfg = >! case args Unit of [prog,out] -> config prog out | _ -> error "expected absolute program and build directory".

>! stage "Clean Generated Units" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.liveProcess spec in cleanGen Unit }
}.

>! stage "Compile Program" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.streamProcess spec in compile Unit }
}.

version = >! stage "Copy Units" {
  with cfg as BuildEnv in {
    handle Ops.Process.run spec -> Ops.liveProcess spec in {
      _ = copyUnits Unit;
      case unwrap (Env.get "ESP_IDF_VERSION") of
        EnvText value -> if value != "" then value else idfVersion (B.setting "IDF_PATH" "")
      | EnvMissing -> idfVersion (B.setting "IDF_PATH" "")
    }
  }
}.

>! stage "Build ESP-IDF" {
  with cfg as BuildEnv in { handle Ops.Process.run spec -> Ops.streamProcess spec in buildIdf version }
}.
