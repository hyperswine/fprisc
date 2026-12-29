# Check the reachable QA64 code across the actual pure MVU module boundary.
H = use "helpers".
check ok why = if ok then Unit else error why.
collectFn name (inside,lines) line =
  if String.startsWith "# fn " line then (String.startsWith "# fn {name} " line,lines)
  else if inside then (True,String.trim line :: lines) else (False,lines).
routine asm name =
  (_,lines) = List.fold (collectFn name) (False,[]) (String.lines asm);
  check (lines != []) "missing QA64 routine {name}" >>
  lines.
indirect lines = List.has "bl fpr_applyN" lines or List.any (String.startsWith "blr ") lines.
direct lines name = List.has "bl fpr_fn_{name}" lines or List.has "b fpr_fn_{name}" lines.
assembly root work name =
  path = "{work}/{name}.s";
  ProcessResult code out err = H.call ["{root}/fpr","compile","--target=qa64","{root}/tests/mvu/{name}.fpr",path] [("FPR_HOME",root)] 120000;
  check (code == 0) "{out}{err}" >>
  readPath path.
native root work name expected =
  path = "{work}/{name}";
  ProcessResult built log why = H.call ["{root}/fpr","build","{root}/tests/mvu/{name}.fpr","-o",path] [("FPR_HOME",root)] 120000;
  _ = check (built == 0) "{log}{why}";
  ProcessResult result stdout stderr = H.call [path] [] 5000;
  check (result == expected) "{name} result {result} {stdout}{stderr}" >>
  stdout.
>! root = H.root Unit;
  work = tempDir "mvu-dispatch";
  lines = routine (assembly root work "dispatch") "main";
  _ = check (not (indirect lines)) "indirect MVU callback" >>
      List.map (fn name -> check (direct lines name) "missing direct {name} in main") ["init","update","view"] >>
      native root work "dispatch" 42;
  worker = assembly root work "dispatch-worker";
  entry = routine worker "main";
  _ = check (direct entry "_x24typed_x2emono_x2emain_x2e0" and not (indirect entry)) "missing specialized worker call";
  clone = routine worker "$typed.mono.main.0";
  _ = check (not (indirect clone or direct clone "drive")) "specialized worker delegates to generic callbacks" >>
      native root work "dispatch-worker" 42;
  captured = assembly root work "dispatch-capture";
  make = routine captured "main";
  _ = check (List.any (String.contains "fpr_obj__x24typed_x2emono_x2emain_x2e1") make) "worker did not capture a specialized body";
  body = routine captured "$typed.mono.main.1";
  _ = check (not (indirect body)) "captured update, subscriptions or view remains indirect" >>
      native root work "dispatch-capture" 42;
  hot = assembly root work "driverhot";
  _ = check (not (indirect (routine hot "main"))) "Game.driver launch became indirect" >>
      List.map (fn callback -> check (direct (List.map String.trim (String.lines hot)) callback) "Game.driver lost direct {callback}") ["update","listen","view"];
  game = native root work "driverhot" 0;
  _ = check (String.contains "game over [mvu:" game and String.contains "1 statics builds" game) game;
  trace = native root work "dispatch-order" 0;
  check (String.lines (String.trim trace) == ["config","capture","field","argument","42"]) "evaluation order: {trace}" >>
  print "MVU direct calls, specialized worker and evaluation order passed".
