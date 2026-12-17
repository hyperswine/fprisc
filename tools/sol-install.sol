profile sol, effects.
B = use "../sol/lib/build".
J = use "std/jsondoc".
Ops = use "../sol/lib/ops".

InstallConfig = Record { root : String, binary : String, prefix : String, output : String }.
InstallEnv = Coeffect InstallConfig.

usage = "sol-install.sol SOURCE_ROOT [--binary FPR] [--prefix PREFIX] [--output ARCHIVE]".

options : (argv : List String | measure argv) -> String -> String -> String -> (String,String,String) | pure.
options argv binary prefix output = case argv of
    [] -> (binary,prefix,output)
  | "--binary" :: value :: rest -> options rest value prefix output
  | "--prefix" :: value :: rest -> options rest binary value output
  | "--output" :: value :: rest -> options rest binary prefix value
  | _ -> error usage.

absolute : String -> String | effect Ops.Process.
absolute path = if path == "" then "" else if String.at path 0 == 47 then path else Ops.queryCommand ["pwd"] + "/" + path.

nullable : String -> String | pure.
nullable path = if path == "" then "null" else J.quote path.

preparePrefix : String -> String | effect Ops.Process.
preparePrefix prefix =
  versions = "{prefix}/libexec/sol";
  target = "{prefix}/bin/sol";
  _ = Ops.runCommand ["mkdir","-p",versions,"{prefix}/bin"];
  _ = (if Ops.testPath "-L" target then
    resolved = Ops.queryCommand ["realpath",target];
    owner = Ops.queryCommand ["dirname",Ops.queryCommand ["dirname",resolved]];
    if owner == Ops.queryCommand ["realpath",versions] then Unit else error "refusing to replace unmanaged {target}"
    else if Ops.testPath "-e" target then error "refusing to replace unmanaged {target}" else Unit);
  versions.

runBundleBuild : String -> List String -> Unit | coeffect InstallEnv, Ops.Workspace | effect Ops.Process, IO.
runBundleBuild exe launcher =
  cfg = get InstallEnv;
  work = get Ops.Workspace;
  argv = List.concat [launcher,["{cfg.root}/tools/sol-bundle-build.sol",cfg.root,exe,work,cfg.prefix,absolute cfg.output],launcher];
  case perform Ops.Process.run (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 out _) -> (case String.split 10 (String.trim out) of
        [id,digest] -> print "\{\"bundle_id\": {J.quote id}, \"prefix\": {nullable cfg.prefix}, \"archive\": {nullable cfg.output}, \"binary_sha256\": {J.quote digest}}"
      | _ -> error "invalid bundle build output")
  | Ok (ProcessResult code _ err) -> error "bundle build exited {code}: {err}"
  | Err why -> error "{why}".

install : Unit -> Unit | coeffect InstallEnv | effect Ops.Process, IO.
install Unit =
  cfg = get InstallEnv;
  _ = (if and (cfg.prefix == "") (cfg.output == "") then error usage else Unit);
  exe = Ops.queryCommand ["realpath",cfg.binary];
  sol = B.setting "SOL" "";
  launcher = if sol == "" then [exe,"sol"] else [sol];
  parent = if cfg.prefix == "" then B.setting "TMPDIR" "/tmp" else preparePrefix cfg.prefix;
  res = with managed (Ops.tempDirIn parent ".sol-stage") as Ops.Workspace in {
    runBundleBuild exe launcher
  };
  case res of
    Ok _ -> Unit
  | Err e -> error e.

>! stage "Install Sol Bundle" {
  handle Ops.Process.run spec -> Ops.liveProcess spec in {
    case args Unit of root :: argv ->
      (binary,prefix,output) = options argv "{root}/fpr" "" "";
      cfg = { root = absolute root, binary = binary, prefix = absolute prefix, output = output };
      with cfg as InstallEnv in { install Unit }
    | _ -> error usage
  }
}.
