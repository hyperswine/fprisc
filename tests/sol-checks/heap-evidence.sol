# The static-arena compiler and reader must agree on exact budget and assembly.
H = use "helpers".
J = use "std/jsondoc".
>! root = H.root Unit; work = tempDir "fpr-heap-evidence"; asm = "{work}/callback.s";
  run = fn argv -> H.call (["{root}/fpr"] + argv) [("FPR_HOME",root)] 45000;
  compile = fn limit -> run ["compile","--profile=bare-metal-builtin","--arc","--lib","--export=seed:public_seed",
    "--heap-budget={limit}","{root}/examples/static-arena/word-state.fpr",asm];
  ProcessResult short _ why = compile 415;
  _ = if short != 0 and Str.contains "needs 416" why then Unit else error "short heap accepted or unexpected refusal: {why}";
  ProcessResult exact _ err = compile 416;
  _ = if exact == 0 then Unit else error err;
  inspect = fn _ -> run ["sol","{root}/tools/static-arena-heap-proof.sol",asm,"416","public_seed"];
  ProcessResult ok output msg = inspect Unit;
  _ = if ok == 0 then Unit else error msg;
  row = unwrap (J.parse output |>? J.get "public_seed");
  _ = if row == J.JObj [("requests",J.JNum 2),("requested_bytes",J.JNum 48),("required_arena_bytes",J.JNum 416)] then Unit else error "wrong identity allocation demand";
  _ = unwrap (H.writeFile "{work}/replacement" (unwrap (Utf8.encode "# replaced assembly\n")));
  _ = case Fs.copyPublishNow "{work}/replacement" asm 65536 True of Ok _ -> Unit | Err why -> error "{why}";
  ProcessResult stale out err = inspect Unit;
  if stale != 0 and Str.contains "invalid compiler heap admission evidence" (out+err) then print "exact heap admitted, short heap and stale evidence refused" else error "stale assembly accepted or unexpected refusal: {out}{err}".
