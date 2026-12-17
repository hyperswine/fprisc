# ARC amendment (25 Nov 2026) A4: Base has no user-visible refcounting.
#  - `Rc.retain` / `Rc.release` are gone; a use is an unbound-name error that
#    says why and what to use instead.
#  - With no Rc.release to free a temporary address box, a manual Builtin
#    access through `Mem.read8 (Addr.add p i)` must not make one: the Tang
#    Nano sieve calls the indexed entries and never Addr.add.
#  - `sendArc` (A2), `sendFrozen`'s deprecated alias, is gone before the
#    freeze: it is an unbound-name error that names `sendFrozen`.
#  - `--arc` is gone (option C, 8 Dec 2026): the flag is refused by name;
#    `--raw` alone is the raw ABI that `--lib`, `--export` and
#    `machineInterrupt` need, and a manual-ABI `machineInterrupt` or `--lib`
#    is refused naming `--raw`. `ARC=1` images are refused by make.
#    (The `--heap-budget` units, which keep the ownership pass internally,
#    are held by heap-evidence.)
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
  else if not (String.contains needle text) then _ = print "FAIL {name}: the error does not say why\n{text}"; ["{name}:message"]
  else _ = print "PASS {name}"; [].
indexed root work env =
  out = "{work}/sieve.s";
  ProcessResult code stdout stderr = H.call (["{root}/fpr","compile"] + builtin + ["{root}/tests/tangnano20k_stress/sieve.fpr",out]) env 180000;
  if code != 0 then _ = print "FAIL sieve: compile exit {code}\n{stdout}{stderr}"; ["sieve:compile"] else
    asm = unwrap (Utf8.decode (unwrap (readBytes out)));
    calls = List.filter (fn l -> String.contains "call" l) (String.lines asm);
    boxed = List.filter (fn l -> String.contains "Addr_x2eadd" l) calls;
    fused = List.filter (fn l -> String.contains "_x24mem_x2eread8at" l or String.contains "_x24mem_x2ewrite8at" l) calls;
    if boxed == [] and fused != [] then _ = print "PASS sieve: indexed, no address box"; []
    else _ = print "FAIL sieve: {List.len boxed} Addr.add calls, {List.len fused} indexed calls"; ["sieve:boxed"].
warned root work env =
  body = "echo self = (from, msg) = receive self; sendFrozen from msg.\nT = use \"std/typedactor\".\nmain = T.withMailbox (fn self -> a = spawn echo; _ = sendArc a (T.address self, 1); print (receiveFrom self a)).\n";
  (code, text) = compileSrc root work env "send-arc" body [];
  # the alias used to compile with a warning; after its removal the only
  # acceptable outcome is a refusal that says what to write instead
  if code == 0 then _ = print "FAIL send-arc: compiled; the alias is removed\n{text}"; ["send-arc:compiled"]
  else if not (String.contains "unbound name: sendArc" text and String.contains "write sendFrozen" text) then _ = print "FAIL send-arc: the error does not name sendFrozen\n{text}"; ["send-arc:message"]
  else _ = print "PASS send-arc: refused, naming sendFrozen"; [].
rv64 = ["--system=bare-metal","--profile=builtin"].
rawCase root work env name body flags want =
  (code, text) = compileSrc root work env name ("profile builtin.\n" + body) (rv64 + flags);
  ok = if want == "" then code == 0 else code != 0 and String.contains want text;
  if ok then _ = print "PASS {name}"; [] else _ = print "FAIL {name}: exit {code}, want {want}\n{text}"; ["{name}"].
optionC root work env =
  word = "f : I64 -> I64 .\nf x = x + I64.truncN 1.\n";
  irq = "machineInterrupt : Word -> Word -> Word -> Unit .\nmachineInterrupt cause pc value = Unit.\nmain : Unit -> Unit .\nmain u = Unit.\n";
  ProcessResult mk out err = H.call ["make","-C",root,"-n","bare-metal-builtin","ARC=1","PROG=tests/builtin.fpr"] env 60000;
  made = if mk != 0 and String.contains "ARC=1 was removed" (out + err) then _ = print "PASS make-arc"; [] else _ = print "FAIL make-arc: exit {mk}\n{out}{err}"; ["make-arc"];
  List.concat [
    rawCase root work env "arc-flag" word ["--arc","--raw","--lib","--export=f"] "--arc was removed by the ARC amendment",
    rawCase root work env "lib-manual" word ["--lib","--export=f"] "need profile builtin with --raw",
    rawCase root work env "lib-raw" word ["--raw","--lib","--export=f"] "",
    rawCase root work env "irq-manual" irq [] "machineInterrupt requires --raw",
    rawCase root work env "irq-raw" irq ["--raw"] "",
    made].
>! root = H.root Unit; work = tempDir "fpr-arc-removal"; e = env root work;
  failed = [];
  failed = List.append failed (refused root work e "rc-release" "profile builtin.\nmain = p = Mem.alloc 8; _ = Mem.free p; Rc.release p.\n" "Rc.release (removed in v1.0: Base has no user-visible refcounting");
  failed = List.append failed (refused root work e "rc-retain" "profile builtin.\nmain = xs = [1]; ys = Rc.retain xs; print ys.\n" "Rc.retain (removed in v1.0");
  failed = List.append failed (indexed root work e);
  failed = List.append failed (warned root work e);
  failed = List.append failed (optionC root work e);
  _ = print "arc-removal: {List.len failed} failures";
  H.settle "arc-removal" root failed.
