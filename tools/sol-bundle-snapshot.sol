# Preserve the order recorded by the installer when rebuilding from an archive.
B = use "../sol/lib/build".
J = use "std/jsondoc".
snapshotNames : unsafe List J.Json -> List String -> List String .
snapshotNames entries acc = case entries of
    [] -> List.rev acc
  | entry :: rest -> snapshotNames rest ((unwrap (J.text entry) + String.fromCode 0) :: acc).
checkout root destination =
  git = ProcessSpec ["git","ls-files","-z","--cached","--others","--exclude-standard"] root [] "" 0;
  sort = ProcessSpec ["sort","-zu"] root [("LC_ALL","C")] "" 0;
  must result = case result of Ok value -> value | Err why -> error "{why}";
  PipelineResult status codes bytes _ = must (Proc.pipeline (PipelineSpec [git,sort] (PipeBytes (Bytes.empty Unit)) (PipeCapture 16777216) PipeOutputInherit 0 PipeFail));
  if status != 0 then error "listing source files failed: {codes}" else
    paths = String.split 0 (unwrap (Utf8.decode bytes));
    files = List.filter (fn path -> if path == "" then False else B.testPath "-f" "{root}/{path}") paths;
    writePath destination (String.join "" (List.map (fn path -> path + String.fromCode 0) files)).
main : Unit -> Unit .
>! case args Unit of [root,destination] ->
    manifest = "{root}/bundle-source.json";
    if B.testPath "-f" manifest then
      value = unwrap (J.parse (readPath manifest) |>? J.get "files");
      case value of
        J.JArr entries ->
          names = snapshotNames entries [];
          writePath destination (String.join "" names)
      | _ -> error "bundle-source.json files must be an array"
    else checkout root destination
  | _ -> error "usage: sol-bundle-snapshot.sol SOURCE_ROOT PATHS".
