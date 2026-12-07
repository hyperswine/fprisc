# Stream the selected source files between tar processes. NUL-separated names
# preserve whitespace, and tar retains relative symlinks and executable bits.
profile sol, effects.
Ops = use "../sol/lib/ops".
Unix = use "../sol/lib/unix".

links = [("launch-sol","fpr"),("core","source/core"),("std","source/std"),("sol","source/sol")].

verifyLink : String -> (String, String) -> Unit.
verifyLink bundle pair =
  (name,target) = pair;
  actual = unwrap (Unix.readLink "{bundle}/{name}");
  if actual == target then Unit else error "unexpected bundle link {bundle}/{name}".

verifyBundle : String -> String -> Unit | effect Ops.Process, IO.
verifyBundle bundle staged =
  _ = Ops.runCommand ["cmp","-s","{bundle}/manifest.json","{staged}/manifest.json"];
  _ = List.map (verifyLink bundle) links;
  Unit.

stageFiles : String -> String -> String -> String -> Unit.
stageFiles root binary bundle inventory =
  source = "{bundle}/source";
  _ = unwrap (Unix.mkdirParents source);
  _ = unwrap (Unix.copyPreserving binary "{bundle}/fpr");
  _ = List.map (fn pair -> (name,target) = pair; unwrap (Unix.symlink target "{bundle}/{name}")) links;
  env = [("COPYFILE_DISABLE","1")];
  create = ProcessSpec ["tar","-cf","-","--null","-T",inventory] root env "" 0;
  extract = ProcessSpec ["tar","-xpf","-"] source env "" 0;
  case Proc.pipeline (PipelineSpec [create,extract] (PipeBytes (Bytes.empty Unit)) PipeDiscard PipeOutputInherit 0 PipeFail) of
    Ok (PipelineResult 0 _ _ _) -> Unit
  | Ok (PipelineResult code statuses _ _) -> error "source staging exited {code}: {statuses}"
  | Err why -> error "{why}".

# One stage either way: a run stages a bundle or verifies one, never both.
>! stage "Stage or Verify Sol Bundle" {
  case args Unit of
    [root,binary,bundle,inventory] -> stageFiles root binary bundle inventory
  | ["verify",bundle,staged] ->
      handle Ops.Process.run spec -> Ops.liveProcess spec in verifyBundle bundle staged
  | _ -> error "usage: sol-bundle-stage.sol ROOT BINARY BUNDLE INVENTORY"
}.
