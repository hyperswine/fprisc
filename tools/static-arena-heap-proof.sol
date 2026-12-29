# Admission uses the checked export inventory emitted by the fresh compiler.
J = use "std/jsondoc".
F = use "toolchain-files".
D = use "../sol/lib/digest".
C = use "static-arena-contract-core".
get obj key = unwrap (J.get key obj).
num obj key = unwrap (J.num (get obj key)).
requireProof ok = if ok then Unit else error "invalid compiler heap admission evidence".
exports doc assemblyHash revision heap symbols =
  _ = requireProof (C.fieldsEqual doc ["schema","target","abi","assembly_sha256","codegen_revision","limit","exports"]) >>
      requireProof (get doc "schema" == J.JStr "builtin-rv64-heap-admission-v1" and get doc "target" == J.JStr "rv64" and get doc "abi" == J.JStr "lp64") >>
      requireProof (num doc "codegen_revision" == revision and num doc "limit" == Numeric.max 1 heap) >>
      requireProof (get doc "assembly_sha256" == J.JStr assemblyHash);
  rows = get doc "exports";
  _ = requireProof (C.fieldsEqual rows symbols);
  _ = List.map (fn symbol ->
    row = get rows symbol;
    _ = requireProof (C.fieldsEqual row ["parameters","result","requests","requested_bytes","required_arena_bytes"]);
    count = num row "requests"; bytes = num row "requested_bytes"; bound = num row "required_arena_bytes";
    requireProof (count >= 0 and bytes >= 0 and bound >= bytes and bound <= heap)) symbols;
  rows.
proof row = J.JObj (List.map (fn key -> (key,get row key)) ["requests","requested_bytes","required_arena_bytes"]).
>! case args Unit of path :: size :: symbols ->
    manifest = unwrap (J.parse (F.readText "{path}.heap.json"));
    rows = exports manifest (unwrap (D.sha256File (F.canonical path))) (parseInt (F.readText "{path}.abirev")) (parseInt size) symbols;
    print (J.render (J.JObj (List.map (fn symbol -> (symbol,proof (get rows symbol))) symbols)))
  | _ -> error "expected ROOT ASSEMBLY HEAP_BYTES EXPORT...".
