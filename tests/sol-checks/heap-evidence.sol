# The static-arena compiler and reader must agree on exact budget and assembly.
H = use "helpers".
J = use "std/jsondoc".
F = use "../../tools/toolchain-files".
>! root = H.root Unit; work = tempDir "fpr-heap-evidence"; asm = "{work}/callback.s";
  run = fn argv -> H.call (["{root}/fpr"] + argv) [("FPR_HOME",root)] 45000;
  compile = fn limit -> run ["compile","--system=bare-metal","--profile=builtin","--lib","--export=seed:public_seed",
    "--heap-budget={limit}","{root}/examples/static-arena/word-state.fpr",asm];
  ProcessResult short _ why = compile 415;
  _ = if short != 0 and String.contains "needs 416" why then Unit else error "short heap accepted or unexpected refusal: {why}";
  ProcessResult exact _ err = compile 416;
  _ = if exact == 0 then Unit else error err;
  inspect = fn _ -> run ["sol","{root}/tools/static-arena-heap-proof.sol",asm,"416","public_seed"];
  ProcessResult ok output msg = inspect Unit;
  _ = if ok == 0 then Unit else error msg;
  row = unwrap (J.parse output |>? J.get "public_seed");
  _ = if row == J.JObj [("requests",J.JNum 2),("requested_bytes",J.JNum 48),("required_arena_bytes",J.JNum 416)] then Unit else error "wrong identity allocation demand";
  path = "{asm}.heap.json"; original = F.readText path; manifest = unwrap (J.parse original);
  publish = fn contents -> fn dest -> staging = tempDir "fpr-proof-control";
    _ = unwrap (H.writeFile "{staging}/replacement" (unwrap (Utf8.encode contents)));
    case Fs.copyPublishNow "{staging}/replacement" dest 65536 True of Ok _ -> Unit | Err why -> error "{why}";
  refused = fn label -> ProcessResult status out err = inspect Unit;
    if status != 0 and String.contains "invalid compiler heap admission evidence" (out+err) then Unit else error "{label} accepted or unexpected refusal: {out}{err}";
  _ = List.map (fn pair -> (key,value) = pair;
    _ = publish (J.render (J.set key value manifest)) path;
    refused key) [("target",J.JStr "rv32"),("abi",J.JStr "lp64d"),("codegen_revision",J.JNum 0),("limit",J.JNum 417)];
  _ = publish original path;
  _ = publish "# replaced assembly\n" asm;
  _ = refused "stale assembly";
  print "exact heap admitted; short budget, mismatched target, ABI, revision, limit and stale assembly refused".
