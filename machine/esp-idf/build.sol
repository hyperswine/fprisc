# Run from the FP-RISC checkout with the ESP-IDF vendor environment configured.
B = use "../../sol/lib/build".
E = use "std/effect".
Ops = use "../../sol/lib/ops".

EspConfig = { root : String, prog : String, out : String, gen : String }.
coeffect BuildEnv : EspConfig.

idfVersion : String -> String | effect Ops.Process.
idfVersion dir =
  ProcessResult status tag _ = unwrap (perform Ops.Process.run (ProcessSpec ["git","describe","--tags"] dir [] "" 0));
  case (status,Str.split 46 (Str.trim tag)) of
    (0,major :: minor :: _) -> if Str.startsWith "v" major then "{substr major 1 (Str.len major)}.{minor}" else Str.trim tag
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

cleanGen : Unit -> Unit | coeffect BuildEnv | effect Ops.Process.
cleanGen _ =
  cfg = get BuildEnv;
  _ = Ops.runCommand ["mkdir","-p",cfg.gen];
  stale = List.filter (Str.endsWith ".s") (ls cfg.gen);
  E.each (fn name -> Ops.runCommand ["rm","-f","{cfg.gen}/{name}"]) stale.

copyUnits : Unit -> Unit | coeffect BuildEnv | effect Ops.Process.
copyUnits _ =
  cfg = get BuildEnv;
  units = List.filter (fn path -> path != "") (Str.lines (readPath "{cfg.gen}/prog.s.units"));
  E.each (fn path -> Ops.runCommand ["cp",path,cfg.gen]) units.

buildIdf : String -> Unit | coeffect BuildEnv | effect Ops.Process.
buildIdf version =
  cfg = get BuildEnv;
  Ops.runCommandEnv [("FPR_GEN_DIR",cfg.gen),("ESP_IDF_VERSION",version)]
    ["idf.py","-C","{cfg.root}/machine/esp-idf/project","-B","{cfg.out}/idf","-DSDKCONFIG={cfg.out}/sdkconfig",
     "-DFPR_ESP_DEBUG={B.setting "FPR_ESP_DEBUG" "0"}","-DFPR_ESP_IO_SMOKE={B.setting "FPR_ESP_IO_SMOKE" "0"}",
     "-DFPR_ESP_STACK_GUARD={B.setting "FPR_ESP_STACK_GUARD" "0"}","build"].

build : String -> String -> Unit.
build prog out =
  root = handle Ops.Process.run spec -> Ops.liveProcess spec in Ops.queryCommand ["pwd","-P"];
  cfg = { root = root, prog = prog, out = out, gen = "{out}/gen" };
  with cfg as BuildEnv in {
    _ = handle Ops.Process.run spec -> Ops.liveProcess spec in {
      _ = stage "Clean Generated Units" { cleanGen Unit };
      Unit
    };
    _ = handle Ops.Process.run spec -> Ops.streamProcess spec in
      stage "Compile Program" { compile Unit };
    version = handle Ops.Process.run spec -> Ops.liveProcess spec in {
      _ = stage "Copy Units" { copyUnits Unit };
      case unwrap (Env.get "ESP_IDF_VERSION") of
        EnvText value -> if value != "" then value else idfVersion (B.setting "IDF_PATH" "")
      | EnvMissing -> idfVersion (B.setting "IDF_PATH" "")
    };
    handle Ops.Process.run spec -> Ops.streamProcess spec in
      stage "Build ESP-IDF" { buildIdf version }
  }.

>! case args Unit of [prog,out] -> build prog out | _ -> error "expected absolute program and build directory".
