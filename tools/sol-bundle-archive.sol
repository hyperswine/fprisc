# Publish only a completely written archive, including when replacing one.
profile sol, effects.
Ops = use "../sol/lib/ops".

pack : String -> String -> String -> Unit | effect Ops.Process.
pack parent name destination =
  dir = Ops.queryCommand ["dirname",destination];
  Ops.runCommand ["mkdir","-p",dir];
  _ = (if Ops.testPath "-d" destination then error "archive destination is a directory: {destination}" else Unit);
  temporary = Ops.queryCommand ["mktemp","{dir}/.sol-bundle.XXXXXX"];
  spec = ProcessSpec ["tar","-czf",temporary,"-C",parent,"--",name] "" [("COPYFILE_DISABLE","1")] "" 0;
  outcome = Ops.tryCommand spec
    |>? (fn _ -> Ops.tryCommand (ProcessSpec ["mv","-f",temporary,destination] "" [] "" 0));
  case outcome of
    Ok _ -> Unit
  | Err failed -> Ops.runCommand ["rm","-f",temporary] >> error "archive publication failed: {failed}".

>! stage "Pack Archive" {
  handle Ops.Process.run spec -> Ops.liveProcess spec in {
    case args Unit of [parent,name,destination] -> pack parent name destination
    | _ -> error "usage: sol-bundle-archive.sol STAGING_DIRECTORY BUNDLE_NAME OUTPUT"
  }
}.
