# Exercise the release workflows with no host files or child processes.
profile sol, effects.
I = use "../../tools/sol-bundle-identity".

check ok msg = if ok then Unit else error msg.
fixture path = I.Ops.fixtureRead [("paths","a" + String.fromCode 0),("hashes","runner\nsource\n")] path.
sortFixture spec = case spec of
    ProcessSpec argv "" [("LC_ALL","C")] input 0 ->
      if (argv == ["awk","!seen[$1]++"] and input == "61 source") or (argv == ["sort"] and input == "61 source\n") then Ok (ProcessResult 0 "61 source\n" "")
      else error "unexpected identity subprocess"
  | _ -> error "unexpected identity process input".

> with "/preview" as I.Ops.Workspace in handle
      I.Ops.FileRead.readText p -> fixture p
    | I.Ops.FileRead.exists _ -> error "unexpected existence check"
    | I.Ops.Process.run spec -> sortFixture spec
    | I.Ops.FileWrite.remove _ -> error "unexpected removal"
    | I.Ops.FileWrite.writeText p body ->
        if p == "/preview/source/bundle-source.json" then
          ( _ = check (String.contains "\"a\"" body) "wrong inventory"; Ok Unit )
        else
          ( _ = check (p == "/preview/manifest.json" and String.contains "\"a\": \"source\"" body) "wrong manifest"; Ok Unit )
  in {
    (id,runner) = I.build "Sol 1.2.3 (scripting API 1)" "Linux" "arm64" "paths" "hashes";
    check (runner == "runner" and String.startsWith "sol-1.2.3-api1-linux-arm64-" id) "wrong bundle identity"
  }.
