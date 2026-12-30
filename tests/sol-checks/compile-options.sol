# `fpr compile` names a flag it does not know (pre-1.0 API audit, 15 Dec 2026).
# An unknown flag used to become an input file: in front of the two files it
# failed with "withBinaryFile: does not exist", after them with the bare usage
# line, and neither said which flag was wrong. Usage goes to standard error.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
fprCall root env args = ProcessResult code out err = H.call (["{root}/fpr"] + args) env 180000; (code, out, err).
refused root work env name args needle =
  (code, out, err) = fprCall root env args;
  if code == 0 then _ = print "FAIL {name}: exit 0; the flag must be refused\n{out}{err}"; [name]
  else if not (String.contains needle err) then _ = print "FAIL {name}: stderr lacks {needle}\n{out}{err}"; [name]
  else _ = print "PASS {name}"; [].
parseRefused root env name args =
  (code, out, err) = fprCall root env args;
  if code == 1 and out == "" and String.contains "I expected a period" err and String.contains "broken.fpr:1:18:" err
  then _ = print "PASS {name}"; []
  else _ = print "FAIL {name} (exit {code}) stdout={out} stderr={err}"; [name].
>! root = H.root Unit; work = tempDir "fpr-compile-options"; e = env root work;
  src = "{work}/hi.fpr"; out = "{work}/hi.s";
  _ = H.writeFile src (unwrap (Utf8.encode "main = print \"hi\".\n"));
  (okCode, okOut, okErr) = fprCall root e ["compile","--system=posix",src,out];
  failed = if okCode == 0 then _ = print "PASS known-flags"; [] else _ = print "FAIL known-flags: exit {okCode}\n{okOut}{okErr}"; ["known-flags"];
  failed = List.append failed (refused root work e "leading" ["compile","--no-safty",src,out] "fpr compile: unknown option --no-safty");
  failed = List.append failed (refused root work e "trailing" ["compile",src,out,"--targt=x64"] "fpr compile: unknown option --targt=x64");
  # a mistyped option names the one spelling near it, with the value that was typed; one near nothing gets no guess
  failed = List.append failed (refused root work e "near-flag" ["compile","--no-safty",src,out] "unknown option --no-safty. Did you mean `--no-safety`?");
  failed = List.append failed (refused root work e "near-key" ["compile",src,out,"--targt=x64"] "unknown option --targt=x64. Did you mean `--target=x64`?");
  failed = List.append failed (refused root work e "near-subcommand" ["chek"] "fpr: unknown subcommand `chek`. Did you mean `fpr check`?");
  failed = List.append failed (refused root work e "far-subcommand" ["zzzz"] "fpr compile [flags]");
  # `fpr build` and `fpr run` name an option they do not take. It used to be
  # taken for the program's file name, and the answer was the bare usage text.
  failed = List.append failed (refused root work e "build-leading" ["build","--keap",src,"-o","{work}/hi"] "fpr build: unknown option --keap. Did you mean `--keep`?");
  failed = List.append failed (refused root work e "build-trailing" ["build",src,"--bogus"] "fpr build: unknown option --bogus\n");
  failed = List.append failed (refused root work e "build-near-key" ["build","--targt=linux-aarch64",src] "fpr build: unknown option --targt=linux-aarch64. Did you mean `--target=linux-aarch64`?");
  failed = List.append failed (refused root work e "build-two-programs" ["build",src,"other.fpr"] "fpr build: I expected one program, but `other.fpr` follows");
  failed = List.append failed (refused root work e "run-leading" ["run","--releese",src] "fpr run: unknown option --releese. Did you mean `--release`?");
  # what follows the program belongs to the program
  (runCode, runOut, runErr) = fprCall root e ["run",src,"--anything"];
  failed = if runCode == 0 and runOut == "hi\n" then _ = print "PASS run-program-arguments"; failed else _ = print "FAIL run-program-arguments: exit {runCode}\n{runOut}{runErr}"; "run-program-arguments" :: failed;
  # One reading for every on/off setting (Compiler.Switch): a value that is
  # not one of the eight words is refused by name, in the compiler and in Sol.
  switchText = "I expected `1`, `true`, `yes` or `on` to switch it on, or `0`, `false`, `no` or `off` to switch it off.";
  failed = List.append failed (refused root work (("FPR_NO_INLINE","maybe") :: e) "switch-compile" ["compile","--system=posix",src,out] "error: I can't read `FPR_NO_INLINE=maybe`. {switchText}");
  failed = List.append failed (refused root work (("FPR_SHARED_MAP","2") :: e) "switch-build" ["build",src,"-o","{work}/hi"] "error: I can't read `FPR_SHARED_MAP=2`. {switchText}");
  failed = List.append failed (refused root work (("SOL_JIT","nope") :: e) "switch-sol" ["sol","-e","print 1"] "error: I can't read `SOL_JIT=nope`. {switchText}");
  (swCode, swOut, swErr) = fprCall root (("FPR_NO_INLINE","false") :: ("FPR_SHARED_MAP","OFF") :: ("SOL_JIT","no") :: e) ["run",src];
  failed = if swCode == 0 and swOut == "hi\n" then _ = print "PASS switch-words"; failed else _ = print "FAIL switch-words: exit {swCode}\n{swOut}{swErr}"; "switch-words" :: failed;
  # options and files follow a subcommand, and the spellings that 1.0 dropped say
  # what to write instead (audit N3)
  failed = List.append failed (refused root work e "bare" ["--profle=base",src,out] "fpr: unknown option --profle=base: options follow a subcommand");
  failed = List.append failed (refused root work e "bare-known" ["--system=posix",src,"{work}/bare.s"] "as in `fpr compile --system=posix`");
  failed = List.append failed (refused root work e "bare-file" [src,"{work}/bare.s"] "which subcommand? `fpr run {src}`");
  failed = if H.isFile "{work}/bare.s" then "a refused call compiled" :: failed else failed;
  failed = List.append failed (refused root work e "old-system" ["compile","--profile=bare-metal",src,out] "unknown option --profile=bare-metal (write --system=bare-metal)");
  failed = List.append failed (refused root work e "old-target" ["compile","--target=riscv32imc",src,out] "unknown option --target=riscv32imc (write --target=rv32)");
  failed = List.append failed (refused root work e "two-words" ["compile","--target","riscv32imc",src,out] "unknown option --target (write --target=NAME)");
  failed = List.append failed (refused root work e "stdcheck-usage" ["stdcheck"] "usage: fpr stdcheck");
  broken = "{work}/broken.fpr";
  _ = H.writeFile broken (unwrap (Utf8.encode "main = print \"hi\"  # missing terminator\n"));
  failed = failed + parseRefused root e "parse-compile" ["compile",broken,out];
  failed = failed + parseRefused root e "parse-check" ["check",broken];
  failed = failed + parseRefused root e "parse-run" ["run",broken];
  failed = failed + parseRefused root e "parse-build" ["build",broken,"-o","{work}/broken"];
  _ = H.writeFile "{work}/importer.fpr" (unwrap (Utf8.encode "Broken = use \"broken\".\nmain = print 1.\n"));
  failed = failed + parseRefused root e "parse-import" ["compile","{work}/importer.fpr",out];
  names = "{work}/names.fpr";
  _ = H.writeFile names (unwrap (Utf8.encode "double : Int -> Int.\ndouble x = x + x.\nmain = print (doubele (double \"x\")).\n"));
  (code, stdout, stderr) = fprCall root e ["compile",names,out];
  failed = if code == 1 and not (String.contains "TYPE ERRORS" stdout) and String.contains "Did you mean 'double'?" stderr and String.contains "I expected `Int` for argument 1 of `double`" stderr
           then failed else _ = print "FAIL type errors on stderr: {stdout}{stderr}"; "type-errors" :: failed;
  (code, stdout, json) = fprCall root e ["compile","--editor-json",names,out];
  failed = if code == 1 and String.contains "\"suggestion\":\"double\"" json and String.contains "\"expected\":\"Int\"" json and String.contains "\"actual\":\"String\"" json
           then failed else _ = print "FAIL structured diagnostic facts"; "editor-facts" :: failed;
  # A module member is suggested from that module, shown as written, at its column.
  _ = H.writeFile "{work}/shapes.fpr" (unwrap (Utf8.encode "helper : Int -> Int.\nhelper x = x * 2.\n"));
  member = "{work}/member.fpr";
  _ = H.writeFile member (unwrap (Utf8.encode "Shapes = use \"shapes\".\nmain = print (Shapes.helpr 3).\n"));
  (code, stdout, stderr) = fprCall root e ["compile",member,out];
  failed = if code == 1 and String.contains "member.fpr:2:15:" stderr and String.contains "I can't find 'helpr' in scope. Did you mean 'helper'?" stderr and not (String.contains "@" stderr)
           then failed else _ = print "FAIL module member suggestion: {stdout}{stderr}"; "member-suggestion" :: failed;
  print "compile-options: {List.len failed} failures" >>
  H.settle "compile-options" root failed.
