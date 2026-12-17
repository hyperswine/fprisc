# Build identity and metadata from the staged bytes, including the staged runner.
profile sol, effects.
Ops = use "../sol/lib/ops".

BundleConfig = Record { root : String, binary : String, work : String, prefix : String, output : String, launcher : List String }.
BundleEnv = Coeffect BundleConfig.

tool name argv =
  cfg = get BundleEnv;
  List.append cfg.launcher ("{cfg.root}/tools/sol-bundle-{name}.sol" :: argv).

checkCommand argv =
  case perform Ops.Process.run (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 _ _) -> True
  | _ -> False.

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

verifyRunner bundle =
  ProcessResult status out err = unwrap (perform Ops.Process.run (ProcessSpec ["{bundle}/fpr","sol","--version"] "" [] "" 30000));
  version = String.trim out;
  if status != 0 then error "runner version check failed: {err}"
  # Bundles depend on the scripting API, not on one release of it.
  else if not (String.startsWith "Sol " version and String.endsWith " (scripting API 1)" version) then error "unexpected runner version {version}"
  else version.

hashBundle bundle paths digests =
  hash = ProcessSpec (tool "hashes" [bundle,paths]) "" [] "" 0;
  case Proc.pipeline (PipelineSpec [hash] (PipeBytes (Bytes.empty Unit)) (PipePublish digests False) PipeOutputInherit 0 PipeFail) of
    Ok (PipelineResult 0 _ _ _) -> Unit
  | failed -> error "hashing bundle failed: {failed}".

snapshotAndStage _ =
  cfg = get BundleEnv;
  _ = Ops.runCommand (tool "snapshot" [cfg.root,"{cfg.work}/paths"]);
  Ops.runCommand (tool "stage" [cfg.root,cfg.binary,"{cfg.work}/bundle","{cfg.work}/paths"]).

hashAndIdentify version =
  cfg = get BundleEnv;
  bundle = "{cfg.work}/bundle";
  paths = "{cfg.work}/paths";
  digests = "{cfg.work}/digests";
  _ = hashBundle bundle paths digests;
  Ops.queryCommand (tool "identity" [bundle,version,Ops.queryCommand ["uname","-s"],Ops.queryCommand ["uname","-m"],paths,digests]).

publishBundle result =
  cfg = get BundleEnv;
  case String.split 10 result of
    [id,digest] ->
      _ = Ops.runCommand ["mv","{cfg.work}/bundle","{cfg.work}/{id}"];
      _ = publish id;
      print result
  | _ -> error "invalid bundle identity result".

# Each stage is its own statement, so `sol --resume` skips the ones that
# finished and hands their results (the runner version, the identity) to the
# rest. The configuration statement runs again on every resume.
cfg = >! case args Unit of
    root :: binary :: work :: prefix :: output :: launcher ->
      { root = root, binary = binary, work = work, prefix = prefix, output = output, launcher = launcher }
  | _ -> error "expected ROOT BINARY WORK_DIRECTORY PREFIX OUTPUT SOL_COMMAND".

>! stage "Snapshot & Stage" {
  with cfg as BundleEnv in { handle Ops.Process.run spec -> Ops.liveProcess spec in snapshotAndStage Unit }
}.

version = >! stage "Verify Runner" {
  handle Ops.Process.run spec -> Ops.liveProcess spec in verifyRunner "{cfg.work}/bundle"
}.

identity = >! stage "Hash & Identify" {
  with cfg as BundleEnv in { handle Ops.Process.run spec -> Ops.liveProcess spec in hashAndIdentify version }
}.

>! stage "Publish Bundle" {
  with cfg as BundleEnv in { handle Ops.Process.run spec -> Ops.liveProcess spec in publishBundle identity }
}.
