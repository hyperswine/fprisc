# Intent: every host example compiles, and the printer services link. One of them
# is started too: the printer host, as a demo, which contacts no printer, on a
# free port of this machine and with its store in the work folder. Nothing else
# opens a camera, a database or a listener.
# Library examples have no main. The Tang Nano programs need board-specific
# primitives and are qualified with their images.
H = use "helpers".
opensslDir key =
  ProcessResult code out err = H.call ["pkg-config","--variable={key}","openssl"] [] 10000;
  if code == 0 and String.trim out != "" then String.trim out else error "OpenSSL {key}: {err}".
job root work native name =
  src = "{root}/examples/{name}";
  argv = if List.has name ["printer-host.fpr","printer-camera.fpr"]
    then List.append ["{root}/fpr","build",src,"-o","{work}/{name}.bin"] native
    else ["{root}/fpr","compile","--system=posix","--check-only",src,"/dev/null"];
  (name, argv, root, [("FPR_HOME",root)], 600000).
report (name,code,out,err) =
  if code == 0 then [] else _ = print "FAIL {name}\n{out}{err}"; [name].
# A program that links may still not start. The printer host did not, from the
# commit that let an actor take its mailbox only once (1ccf3f41): it stopped
# before it answered anybody, and the check that only built it passed. So it is
# started here and gets the questions that a deployed one gets.
started root work =
  argv = ["{work}/printer-host.fpr.bin","--demo","--port=0","--auth={root}/examples/printer-dashboard/auth.json","--store={work}/printer-demo"];
  (said, child) = Child.expect "gateway-ready " 20000 (unwrap (Child.open argv));
  (port, child2) = Child.expect "\n" 5000 child;
  problem = case (said, port) of
      (Ok _, Ok text) ->
        base = "http://127.0.0.1:{String.trim (H.text text)}";
        ProcessResult code out err = H.call ["{root}/fpr","sol","{root}/examples/printer-dashboard/smoke.sol",base] [("FPR_HOME",root)] 60000;
        if code == 0 then "" else "{out}{err}"
    | (Err why, _) -> "it never said gateway-ready: {why}"
    | (_, Err why) -> "it did not say its port: {why}";
  _ = Child.kill child2;
  if problem == "" then [] else _ = print "FAIL printer-host.fpr, started: {problem}"; ["printer-host.fpr, started"].
main : unsafe Unit -> Unit.
main u =
  root = H.root Unit;
  work = tempDir "host-examples";
  files = List.filter (fn name -> String.endsWith ".fpr" name and not (String.startsWith "tangnano20k_" name)) (ls "{root}/examples");
  names = List.append files ["ideal/todo.fpr"];
  _ = if List.has "printer-host.fpr" files and List.has "printer-camera.fpr" files then Unit else error "missing printer examples";
  inc = opensslDir "includedir";
  lib = opensslDir "libdir";
  native = ["--with","machine/unix/tls_openssl.c","--with","machine/unix/crypto_openssl.c",
            "--cflag","-I{inc}","--link","-L{lib}","--link","-lssl","--link","-lcrypto"];
  built = List.concat (List.map report (H.parallel 2 (List.map (job root work native) names)));
  failed = if List.has "printer-host.fpr" built then built else List.append built (started root work);
  if failed == [] then print "host examples: {List.len names} passed, and the printer host starts" else error "host examples failed: {failed}".
>! main Unit.
