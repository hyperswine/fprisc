# The installer validates the existing launcher and installed bundle first.
# Stage the relative symlink beside the destination so mv can rename atomically.
profile sol, effects.
Ops = use "../sol/lib/ops".

activateIn : String -> String -> String -> Result Unit String | coeffect Ops.Workspace | effect Ops.Process.
activateIn bin id renameFlag =
  link = Ops.workspacePath "sol";
  case perform Ops.Process.run (ProcessSpec ["ln","-s","../libexec/sol/{id}/launch-sol",link] "" [] "" 0) of
    Ok (ProcessResult 0 _ _) ->
      (case perform Ops.Process.run (ProcessSpec ["mv","-f",renameFlag,link,"{bin}/sol"] "" [] "" 0) of
        Ok (ProcessResult 0 _ _) -> Ok Unit
      | Ok (ProcessResult code _ err) -> Err "mv exited {code}: {err}"
      | Err msg -> Err msg)
  | Ok (ProcessResult code _ err) -> Err "ln exited {code}: {err}"
  | Err msg -> Err msg.

activate : String -> String -> Unit | effect Ops.Process, IO.
activate bin id =
  renameFlag = if Ops.queryCommand ["uname","-s"] == "Linux" then "-T" else "-h";
  res = with managed (Ops.tempDirIn bin ".sol-activate") as Ops.Workspace in {
    activateIn bin id renameFlag
  };
  case res of
    Ok (Ok _) -> Unit
  | Ok (Err why) -> error "launcher activation failed: {why}"
  | Err why -> error "launcher activation failed: {why}".

>! stage "Activate Launcher" {
  handle Ops.Process.run spec -> Ops.liveProcess spec in {
    case args Unit of [bin,id] -> activate bin id
    | _ -> error "usage: sol-bundle-activate.sol BIN_DIRECTORY BUNDLE_ID"
  }
}.
