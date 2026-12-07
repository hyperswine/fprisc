# Publish only a completely written archive, including when replacing one.
profile sol, effects.
Ops = use "../sol/lib/ops".

pack : String -> String -> String -> Unit | effect Ops.Process.
pack parent name destination =
  dir = Ops.queryCommand ["dirname",destination];
  _ = Ops.runCommand ["mkdir","-p",dir];
  _ = (if Ops.testPath "-d" destination then error "archive destination is a directory: {destination}" else Unit);
  temporary = Ops.queryCommand ["mktemp","{dir}/.sol-bundle.XXXXXX"];
  spec = ProcessSpec ["tar","-czf",temporary,"-C",parent,"--",name] "" [("COPYFILE_DISABLE","1")] "" 0;
  outcome = case perform Ops.Process.run spec of
    Ok (ProcessResult 0 _ _) ->
      (case perform Ops.Process.run (ProcessSpec ["mv","-f",temporary,destination] "" [] "" 0) of
        Ok (ProcessResult 0 _ _) -> Ok Unit
      | Ok (ProcessResult code _ err) -> Err "mv exited {code}: {err}"
      | Err msg -> Err msg)
  | Ok (ProcessResult code _ err) -> Err "tar exited {code}: {err}"
  | Err msg -> Err msg;
  case outcome of
    Ok _ -> Unit
  | Err failed -> _ = Ops.runCommand ["rm","-f",temporary]; error "archive publication failed: {failed}".

>! stage "Pack Archive" {
  handle Ops.Process.run spec -> Ops.liveProcess spec in {
    case args Unit of [parent,name,destination] -> pack parent name destination
    | _ -> error "usage: sol-bundle-archive.sol STAGING_DIRECTORY BUNDLE_NAME OUTPUT"
  }
}.
