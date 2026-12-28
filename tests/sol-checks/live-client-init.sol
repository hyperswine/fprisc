# End-to-end Live.withClientInit protocol & runtime verification.
# Builds tests/clientinit.fpr, examples/inventory.fpr, and tests/clientlive.fpr,
# then runs tests/check_client_init.cjs over real loopback HTTP + WebSocket.
# Requires Node with built-in WebSocket (Node 22+); without it, skips cleanly
# just like sol-live.sol.
H = use "helpers".

buildBin root src out =
  ProcessResult code so se = H.call ["{root}/fpr","build","{root}/{src}","-o",out] [] 180000;
  if code == 0 then Unit else error "live-client-init: failed to build {src}: {so}\n{se}".

main : unsafe Unit -> Unit .
main u =
  root = H.root Unit;
  dir = tempDir "fpr-live-client-init";
  binInit = "{dir}/clientinit";
  binInv = "{dir}/inventory";
  binLive = "{dir}/clientlive";
  _ = buildBin root "tests/clientinit.fpr" binInit;
  _ = buildBin root "examples/inventory.fpr" binInv;
  _ = buildBin root "tests/clientlive.fpr" binLive;
  hasWs = case Proc.runNow (ProcessSpec ["node","-e","process.stdout.write(typeof WebSocket)"] "" [] "" 10000) of
      Ok (ProcessResult nc no _) -> nc == 0 and no == "function"
    | Err _ -> False;
  _ = (if hasWs then
        ProcessResult rc ro re = H.call ["node","{root}/tests/check_client_init.cjs"]
          [("BIN_INIT", binInit), ("BIN_INV", binInv), ("BIN_LIVE", binLive)] 120000;
        if rc == 0 then print (String.trim ro)
        else error "live-client-init: node checks failed ({rc}):\n{ro}\n{re}"
       else print "live-client-init: no Node WebSocket here; skipped runtime harness (builds PASS)");
  print "live-client-init: PASS".

>! main Unit.
