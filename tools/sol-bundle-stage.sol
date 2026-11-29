# Stream the selected source files between tar processes. NUL-separated names
# preserve whitespace, and tar retains relative symlinks and executable bits.
B = use "../sol/lib/build".
Unix = use "../sol/lib/unix".
links = [("launch-sol","fpr"),("core","source/core"),("std","source/std"),("sol","source/sol")].
verifyLink bundle pair =
  (name,target) = pair;
  actual = unwrap (Unix.readLink "{bundle}/{name}");
  if actual == target then Unit else error "unexpected bundle link {bundle}/{name}".
stage root binary bundle inventory =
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
>! case args Unit of [root,binary,bundle,inventory] -> stage root binary bundle inventory
  | ["verify",bundle,staged] -> _ = B.command ["cmp","-s","{bundle}/manifest.json","{staged}/manifest.json"]; _ = List.map (verifyLink bundle) links; Unit
  | _ -> error "usage: sol-bundle-stage.sol ROOT BINARY BUNDLE INVENTORY".
