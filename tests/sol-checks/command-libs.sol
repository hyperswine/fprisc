P = use "sol/lib/proc".
Git = use "sol/lib/git".
Unix = use "sol/lib/unix".
Fifo = use "sol/lib/fifo".
C = use "sol/lib/project".

git path args = C.command (["git","-C",path] + args).
gitChecks dir =
  _ = git dir ["init","--quiet"];
  _ = C.writeText "{dir}/tracked" "initial";
  _ = git dir ["add","tracked"];
  _ = git dir ["-c","user.name=Fixture","-c","user.email=fixture@example.invalid","commit","--quiet","-m","first"];
  sub = "{dir}/nested directory";
  _ = unwrap (Unix.mkdirParents sub);
  repo = Git.repo sub;
  _ = C.check "root from a subdirectory" (unwrap (Git.worktreeRoot repo) == String.trim (git dir ["rev-parse","--show-toplevel"]));
  _ = C.check "Git configured abbreviation" (unwrap (Git.shortHead repo) == String.trim (git dir ["rev-parse","--short","HEAD"]));
  _ = C.writeText "{dir}/untracked" "ignored by tracked query";
  _ = C.check "untracked file" (Git.hasTrackedChanges repo == Ok False);
  _ = C.writeText "{dir}/tracked" "modified";
  _ = C.check "unstaged change" (Git.hasTrackedChanges repo == Ok True);
  _ = git dir ["add","tracked"];
  C.check "staged change" (Git.hasTrackedChanges repo == Ok True).

awaitReady : String -> (tries : Int | measure tries) -> Unit.
awaitReady log tries | tries <= 0 = error "missing live stderr".
awaitReady log tries = if readNow log == "ready\n" then Unit else
  _ = sleepMs 10; awaitReady log (tries - 1).

processChecks dir =
  log = "{dir}/merged log";
  fifo = "{dir}/keys *";
  _ = unwrap (Fifo.create fifo);
  # The reader needs two successive writers. fd 3 keeps it alive between them.
  cmd = P.inDir dir (P.spec ["sh","-c","printf 'ready\\n' >&2; \{ IFS= read -r a; IFS= read -r b; } < \"$1\"; printf '%s|%s' \"$a\" \"$b\"; exit 7","fixture",fifo]);
  job = unwrap (P.startLoggedWithFifo log fifo (P.withTimeout 5000 cmd));
  _ = unwrap (Fifo.write 3000 fifo (unwrap (Utf8.encode "a b\n")));
  _ = awaitReady log 100;
  _ = unwrap (Fifo.write 3000 fifo (unwrap (Utf8.encode "*\n")));
  PipelineResult status _ _ _ = C.need (Proc.wait job);
  _ = C.check "merged bytes and exit status" (status == 7 and readNow log == "ready\na b|*");
  case Fifo.write 100 fifo (Bytes.empty Unit) of Err _ -> Unit | Ok _ -> error "orphan FIFO write should time out".
>! dir = tempDir "sol-command-libs"; _ = gitChecks dir; _ = processChecks dir; print "Git, live log and FIFO checks passed".
