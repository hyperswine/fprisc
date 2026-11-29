# Port of the retired tests/check_posix_embed.sh: embed an ExtBase program in
# an Apple Silicon host and exercise repeated runs in one process. Run from
# the repository root against a rebuilt local compiler. Other hosts skip.
B = use "../sol/lib/build".
mustRun argv cwd env millis =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec argv cwd env "" millis));
  if code != 0 then error "command failed ({code}): {argv}\n{err}{out}"
  else (_ = (if out != "" then print (Str.trim out) else Unit); Unit).
main : unsafe Unit -> Unit.
main u =
  system = B.query ["uname", "-s"];
  machine = B.query ["uname", "-m"];
  if system != "Darwin" or machine != "arm64" then print "SKIP: POSIX embedding requires Apple Silicon"
  else
    root = B.setting "FPR_HOME" (B.query ["pwd", "-P"]);
    fpr = B.setting "FPR" "{root}/fpr";
    fixtures = "{root}/tests/posix_embed";
    _ = (if B.testPath "-f" "{fixtures}/main.fpr" then Unit
         else error "run from the FP-RISC repository root (missing tests/posix_embed/main.fpr)");
    work = tempDir "fpr-posix-embed";
    cache = B.setting "XDG_CACHE_HOME" "{work}/cache";
    _ = B.command ["mkdir", "-p", cache];
    _ = B.command ["cp", "{fixtures}/main.fpr", "{fixtures}/resources.c", "{fixtures}/host.c", work];
    env = [("XDG_CACHE_HOME", cache), ("FPR_HOME", root)];
    _ = mustRun [fpr, "build", "{work}/main.fpr", "--embed", "--with", "{work}/resources.c",
                 "--link", "-Wl,-exported_symbol,_embedded_resources_reaped",
                 "--link", "-Wl,-exported_symbol,_embedded_in_guest",
                 "--link", "-Wl,-exported_symbol,_embedded_leave_guest",
                 "--link", "-Wl,-exported_symbol,_embedded_finish_job",
                 "-o", "{work}/libEmbedded.dylib"] root env 600000;
    _ = mustRun ["cc", "-I", "{root}/machine/unix", "{work}/host.c", "-L", work, "-lEmbedded",
                 "-Wl,-rpath,@executable_path", "-o", "{work}/host"] root [] 120000;
    host = "{work}/host";
    cases = [("normal","7"),("exit","23"),("panic","1"),("spawn","7"),("timeout","7"),
             ("exec","7"),("bad-heap","2"),("resources","7"),("job-active","-3"),
             ("race","7"),("dns-active","-3")];
    _ = List.map (fn pair -> (mode, expected) = pair; mustRun [host, mode, expected] work [] 180000) cases;
    print "POSIX embed checks passed".
>! main Unit.
