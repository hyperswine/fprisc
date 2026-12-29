F = use "toolchain-files".
J = use "std/jsondoc".
D = use "../sol/lib/digest".
sources = ["machine/builtin/heap.c","machine/builtin/arc.c","machine/virt/memshim.c","machine/builtin/builtin.h","machine/builtin/uniform.inc","machine/builtin/uniform-aggregate.inc","runtime/fpr.h",
  "compiler/Codegen/Heap.hs","compiler/Codegen/ResourceGraph.hs","compiler/Codegen/Frame.hs","compiler/Codegen/Calling.hs","compiler/Codegen/Selected.hs","compiler/Codegen/IR.hs","compiler/Codegen/Export/Plan.hs",
  "compiler/Codegen/Target/RV/Export.hs","compiler/Codegen/Target/RV.hs","compiler/Codegen/Target/RV/ScalarAdapters.hs",
  "compiler/Codegen/Target/Select.hs","compiler/Codegen/Protocol.hs","compiler/Codegen/ControlFlow.hs","compiler/Codegen/Summary.hs","compiler/Codegen/Placement.hs"].
fieldsEqual obj names =
  actual = List.map (fn p -> (name,_) = p; name) (unwrap (J.fields obj));
  List.len actual == List.len names and List.all (fn key -> List.has key actual) names.
verify : unsafe String -> String -> J.Json .
verify root path =
  contract = unwrap (J.parse (F.readText path));
  if not (fieldsEqual contract ["schema","description","sources_sha256"]) then error "invalid audited heap contract fields" else
    if unwrap (J.get "schema" contract) != J.JStr "builtin-rv64-c-heap-v1" then error "unsupported audited heap contract" else
      hashes = unwrap (J.get "sources_sha256" contract);
      if not (fieldsEqual hashes sources) then error "audited heap contract does not cover its complete policy/runtime dependencies" else
        _ = verifySources root hashes sources;
        contract.
verifySources : unsafe String -> J.Json -> List String -> Unit .
verifySources root hashes remaining = case remaining of
    [] -> Unit
  | name :: rest ->
    unwrap (J.get name hashes |>? J.text |>? verifyHash root name) >>
    verifySources root hashes rest.

verifyHash : String -> String -> String -> Result Unit String .
verifyHash root name expected =
  if String.len expected != 64 or not (List.all (fn c -> String.find c "0123456789abcdef" >= 0) (String.codes expected))
  then Err "invalid audited source hash: {name}"
  else D.sha256File (F.canonical "{root}/{name}") |>? (fn actual ->
    if actual == expected then Ok Unit else Err "audited runtime/heap contract changed: {name}").
