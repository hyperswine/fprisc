# Build identity and metadata from the staged bytes, including the staged runner.
Ops = use "../sol/lib/ops".

BundleConfig = { root : String, binary : String, work : String, prefix : String, output : String, launcher : List String }.
coeffect BundleEnv : BundleConfig.

tool : String -> List String -> List String | coeffect BundleEnv.
tool name argv =
  cfg = get BundleEnv;
  List.append cfg.launcher ("{cfg.root}/tools/sol-bundle-{name}.sol" :: argv).

checkCommand : List String -> Bool | effect Ops.Process.
checkCommand argv =
  case perform Ops.Process.run (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 _ _) -> True
  | _ -> False.

publish : String -> Unit | coeffect BundleEnv | effect Ops.Process.
publish id =
  cfg = get BundleEnv;
  staged = "{cfg.work}/{id}";
  _ = (if cfg.output == "" then Unit else Ops.runCommand (tool "archive" [cfg.work,id,cfg.output]));
  if cfg.prefix == "" then Unit else
    versions = "{cfg.prefix}/libexec/sol";
    final = "{versions}/{id}";
    # Move into the versions parent. A concurrent install of the same ID
    # can win the rename, in which case validate the winner before use.
    moved = if Ops.testPath "-e" final then False else checkCommand ["mv",staged,versions];
    _ = (if moved then Unit else
      if not (checkCommand (tool "stage" ["verify",final,staged])) then error "existing bundle is corrupt: {final}" else
      if not (checkCommand (tool "hashes" ["verify",final,"{cfg.work}/paths","{cfg.work}/digests"])) then error "existing bundle is corrupt: {final}" else Unit);
    Ops.runCommand (tool "activate" ["{cfg.prefix}/bin",id]).

verifyRunner : String -> String | effect Ops.Process.
verifyRunner bundle =
  ProcessResult status out err = unwrap (perform Ops.Process.run (ProcessSpec ["{bundle}/fpr","sol","--version"] "" [] "" 30000));
  version = Str.trim out;
  if status != 0 then error "runner version check failed: {err}"
  else if version != "Sol 0.14.0-dev (scripting API 1)" then error "unexpected runner version {version}"
  else version.

hashBundle : String -> String -> String -> Unit | coeffect BundleEnv.
hashBundle bundle paths digests =
  hash = ProcessSpec (tool "hashes" [bundle,paths]) "" [] "" 0;
  case Proc.pipeline (PipelineSpec [hash] (PipeBytes (Bytes.empty Unit)) (PipePublish digests False) PipeOutputInherit 0 PipeFail) of
    Ok (PipelineResult 0 _ _ _) -> Unit
  | failed -> error "hashing bundle failed: {failed}".

build : Unit -> Unit | coeffect BundleEnv | effect Ops.Process.
build _ =
  cfg = get BundleEnv;
  bundle = "{cfg.work}/bundle";
  paths = "{cfg.work}/paths";
  digests = "{cfg.work}/digests";
  _ = stage "Snapshot & Stage" {
    _ = Ops.runCommand (tool "snapshot" [cfg.root,paths]);
    Ops.runCommand (tool "stage" [cfg.root,cfg.binary,bundle,paths])
  };
  version = stage "Verify Runner" { verifyRunner bundle };
  result = stage "Hash & Identify" {
    _ = hashBundle bundle paths digests;
    Ops.queryCommand (tool "identity" [bundle,version,Ops.queryCommand ["uname","-s"],Ops.queryCommand ["uname","-m"],paths,digests])
  };
  case Str.split 10 result of
    [id,digest] ->
      _ = stage "Publish Bundle" {
        _ = Ops.runCommand ["mv",bundle,"{cfg.work}/{id}"];
        publish id
      };
      print result
  | _ -> error "invalid bundle identity result".

>! case args Unit of
    root :: binary :: work :: prefix :: output :: launcher ->
      cfg = { root = root, binary = binary, work = work, prefix = prefix, output = output, launcher = launcher };
      with cfg as BundleEnv in
        handle Ops.Process.run spec -> Ops.liveProcess spec in
          build Unit
  | _ -> error "expected ROOT BINARY WORK_DIRECTORY PREFIX OUTPUT SOL_COMMAND".
