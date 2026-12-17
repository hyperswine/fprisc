# Exercise the release workflows with no host files or child processes.
profile sol, effects.
H = use "../../tools/sol-bundle-hashes".
fixture path = H.Ops.fixtureRead [("paths","a" + String.fromCode 0),("hashes","runner\nsource\n")] path.
digestFixture path = case path of
    "/virtual/fpr" -> Ok "runner"
  | "/virtual/target" -> Ok "source"
  | _ -> Err "not a regular file".
resolveFixture spec = case spec of
    ProcessSpec ["realpath","/virtual/source/a"] "" [] "" 0 -> Ok (ProcessResult 0 "/virtual/target\n" "")
  | _ -> error "unexpected digest subprocess".
> with "/virtual" as H.Ops.Workspace in handle
      H.Ops.FileRead.readText p -> fixture p
    | H.Ops.FileRead.exists _ -> error "unexpected existence check"
    | H.FileDigest.sha256 p -> digestFixture p
    | H.Ops.Process.run spec -> resolveFixture spec
  in { H.verify (H.files "paths") ["runner","source"] }.

# Change the failure policy at the boundary. Refuse the fallback before a
# subprocess can run, then recover at the call site of the same digest helper.
> result = handle
      H.FileDigest.sha256 _ -> Err "unavailable"
    | H.Ops.Process.run _ -> exit "blocked fallback"
  in { H.digest "/unavailable" };
  if result == "blocked fallback" then Unit else error "fallback policy ignored".
