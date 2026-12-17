# Compile only. No camera, database, listener or printer is opened.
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
  failed = List.concat (List.map report (H.parallel 2 (List.map (job root work native) names)));
  if failed == [] then print "host examples: {List.len names} passed" else error "host examples failed: {failed}".
>! main Unit.
