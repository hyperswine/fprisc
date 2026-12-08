# ARC amendment (25 Nov 2026) A4: Base has no user-visible refcounting.
#  - `Rc.retain` / `Rc.release` are gone; a use is an unbound-name error that
#    says why and what to use instead.
#  - With no Rc.release to free a temporary address box, a manual Builtin
#    access through `Mem.read8 (Addr.add p i)` must not make one: the Tang
#    Nano sieve calls the indexed entries and never Addr.add.
#  - `sendArc` (A2) still compiles as `sendFrozen` until the freeze, with a
#    warning that names `sendFrozen`.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
compileSrc root work env name body args =
  src = "{work}/{name}.fpr"; out = "{work}/{name}.s";
  _ = H.writeFile src (unwrap (Utf8.encode body));
  ProcessResult code stdout stderr = H.call (["{root}/fpr","compile"] + args + [src,out]) env 180000;
  (code, stdout + stderr).
builtin = ["--system=bare-metal","--profile=builtin","--target=rv32"].
refused root work env name body needle =
  (code, text) = compileSrc root work env name body builtin;
  if code == 0 then _ = print "FAIL {name}: compiled; A4 wants an error\n{text}"; ["{name}:compiled"]
  else if not (Str.contains needle text) then _ = print "FAIL {name}: the error does not say why\n{text}"; ["{name}:message"]
  else _ = print "PASS {name}"; [].
indexed root work env =
  out = "{work}/sieve.s";
  ProcessResult code stdout stderr = H.call (["{root}/fpr","compile"] + builtin + ["{root}/tests/tangnano20k_stress/sieve.fpr",out]) env 180000;
  if code != 0 then _ = print "FAIL sieve: compile exit {code}\n{stdout}{stderr}"; ["sieve:compile"] else
    asm = unwrap (Utf8.decode (unwrap (readBytes out)));
    calls = List.filter (fn l -> Str.contains "call" l) (Str.lines asm);
    boxed = List.filter (fn l -> Str.contains "Addr_x2eadd" l) calls;
    fused = List.filter (fn l -> Str.contains "_x24mem_x2eread8at" l or Str.contains "_x24mem_x2ewrite8at" l) calls;
    if boxed == [] and fused != [] then _ = print "PASS sieve: indexed, no address box"; []
    else _ = print "FAIL sieve: {List.len boxed} Addr.add calls, {List.len fused} indexed calls"; ["sieve:boxed"].
warned root work env =
  body = "echo self = (from, msg) = receive self; sendFrozen from msg.\nmain = me = myself 0; a = spawn echo; _ = sendArc a (me, 1); print (receiveFrom me a).\n";
  (code, text) = compileSrc root work env "send-arc" body [];
  if code != 0 then _ = print "FAIL send-arc: compile exit {code}\n{text}"; ["send-arc:compile"]
  else if not (Str.contains "sendArc is deprecated: use sendFrozen" text) then _ = print "FAIL send-arc: no deprecation warning\n{text}"; ["send-arc:warning"]
  else _ = print "PASS send-arc: compiles with a warning naming sendFrozen"; [].
>! root = H.root Unit; work = tempDir "fpr-arc-removal"; e = env root work;
  failed = [];
  failed = List.append failed (refused root work e "rc-release" "profile builtin.\nmain = p = Mem.alloc 8; _ = Mem.free p; Rc.release p.\n" "Rc.release (removed in v1.0: Base has no user-visible refcounting");
  failed = List.append failed (refused root work e "rc-retain" "profile builtin.\nmain = xs = [1]; ys = Rc.retain xs; print ys.\n" "Rc.retain (removed in v1.0");
  failed = List.append failed (indexed root work e);
  failed = List.append failed (warned root work e);
  _ = print "arc-removal: {List.len failed} failures";
  H.settle "arc-removal" root failed.
