# End-to-end LiveReload reliability verification.
# Exercises `fpr watch` (project-mode fpr.toml [reload] and explicit --module name=path)
# together with `Live.withReload` + `Browser.noticeAdopted` over real loopback HTTP + WebSocket:
#   v1 -> WS state mutation -> compatible v2 -> syntax/type refusal -> ABI refusal -> v3 recovery,
#   then an undo, a second save during a publication and a stop in the middle of one.
# The harness starts `fpr watch` four times.  The deadlines below (build 180 s, harness
# 270 s) add up to less than this check's own in tests/sol-checks.tsv, so a harness that
# hangs is reported by name.  Without Node only the build runs here: publish-reload.sol
# covers the undo and the stopped publisher with no browser.
H = use "helpers".

main : unsafe Unit -> Unit .
main u =
  root = H.root Unit;
  dir = tempDir "fpr-live-reload";
  bin = "{dir}/livereload_web";
  ProcessResult bc bo be = H.call ["{root}/fpr","build","{root}/tests/livereload_web.fpr","-o",bin] [] 180000;
  _ = (if bc == 0 then Unit else error "live-reload: failed to build tests/livereload_web.fpr: {bo}\n{be}");
  hasWs = case Proc.runNow (ProcessSpec ["node","-e","process.stdout.write(typeof WebSocket)"] "" [] "" 10000) of
      Ok (ProcessResult nc no _) -> nc == 0 and no == "function"
    | Err _ -> False;
  _ = (if hasWs then
        ProcessResult rc ro re = H.call ["node","{root}/tests/check_live_reload.cjs"]
          [("FPR_BIN", "{root}/fpr")] 270000;
        if rc == 0 then print (String.trim ro)
        else error "live-reload: node checks failed ({rc}):\n{ro}\n{re}"
       else print "live-reload: no Node WebSocket here; skipped runtime harness (build PASS)");
  print "live-reload: PASS".

>! main Unit.
