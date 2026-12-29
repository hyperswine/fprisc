# `fpr describe` and what check, build, run and test take from the same
# description (sol-vm/Project.hs; docs/2026-12-21-PROJECT-DESCRIPTION.md):
# module aliases resolve in a project, a feature can be overridden on every
# project command and an undeclared one is refused, a cross target reaches the
# flags, a bad [aliases] entry is an error with its line, and the project's
# module roots do not reach the program `fpr run` starts.
H = use "helpers".
text s = unwrap (Utf8.encode s).
sys cwd argv = ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec argv cwd [] "" 60000));
  if c == 0 then o else error "project-describe: {argv}: {o}{e}".
put path s = _ = sys "" ["sh","-c","mkdir -p \"$(dirname \"$0\")\"",path]; _ = sys "" ["rm","-f",path]; H.writeFile path (text s).
# fpr in a directory, with the caller's FPR_PATH as given: (exit, stdout + stderr)
fpr ctx cwd argv = (root, work) = ctx;
  env = [("FPR_HOME",root),("FPR_PATH","/caller/root"),("FPR_ALIASES",""),("XDG_CACHE_HOME","{work}/cache"),("XDG_DATA_HOME","{work}/data")];
  ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr"] argv) cwd env "" 300000)); (c, o + e).
expect what ok out = if ok then Unit else error "project-describe: {what}:\n{out}".
passes ctx cwd what argv needle = (c, o) = fpr ctx cwd argv; expect what (c == 0 and String.contains needle o) "exit {c}: {o}".
refuses ctx cwd what argv needle = (c, o) = fpr ctx cwd argv; expect what (c == 2 and String.contains needle o) "exit {c}: {o}".
fails ctx cwd what argv needle = (c, o) = fpr ctx cwd argv; expect what (c == 1 and String.contains needle o) "exit {c}: {o}".

manifest version target aliases = String.join "\n" [
  "manifest = 1", "", "[project]", "name = \"demo\"", "version = \"0.1.0\"", "kind = \"cli\"", "entry = \"src/main.fpr\"", "",
  "[toolchain]", "fpr = \"{version}\"", "", target,
  "[paths]", "roots = [\"extra\"]", "", "[features]", "opt = false", "", "[feature_roots]", "opt = [\"opt\"]", "",
  "[aliases]", aliases, "", "[metadata]", "team = \"desktop\"", ""].
good = "ui = \"vendor/ui\"\nlist = \"std/list\"".

>! root = H.root Unit;
  work = tempDir "project-describe";
  ctx = (root, work);
  app = "{work}/demo";
  (vc, vout) = fpr ctx work ["--version"];
  version = String.trim (List.last (String.split 32 (String.trim vout)));
  _ = expect "version" (vc == 0 and version != "") vout >>
      put "{app}/vendor/ui.fpr" "title = \"vendor-ui\".\n" >>
      put "{app}/vendor/ui/button.fpr" "label = \"button\".\n" >>
      put "{app}/extra/ex.fpr" "x = 7.\n" >>
      put "{app}/opt/optmod.fpr" "o = 41.\n" >>
      put "{app}/fpr.toml" (manifest version "" good);
  # aliases: a project folder, a module under it, and a module by name
  _ = put "{app}/src/main.fpr" "Ui = use \"ui\".\nB = use \"ui/button\".\nL = use \"list\".\nE = use \"ex\".\nP = use \"std/program\".\nmain = print \"\{Ui.title\} \{B.label\} \{L.sum [1, 2, E.x]\} path=\{P.envOr \"-\" \"FPR_PATH\"\} aliases=\{P.envOr \"-\" \"FPR_ALIASES\"\}\".\n" >>
      passes ctx app "check with aliases" ["check"] "1 file ok";
  # the program is started in the caller's environment, not the build's
  _ = passes ctx app "run with aliases" ["run"] "vendor-ui button 10 path=/caller/root aliases=\n" >>
      passes ctx app "describe json" ["describe","--json"] "\"moduleAliases\": \{\"ui\": \"{app}/vendor/ui\", \"list\": \"std/list\"\}" >>
      passes ctx app "metadata" ["describe","--json"] "\"metadata\": \{\"team\": \"desktop\"\}" >>
      passes ctx app "host flags" ["describe","--json"] "\"flags\": [\"--system=posix\"]";
  # a feature is off unless the manifest or the command turns it on
  _ = put "{app}/src/main.fpr" "O = use \"optmod\".\nmain = print \"opt \{O.o\}\".\n" >>
      fails ctx app "feature off" ["check"] "no such module file" >>
      passes ctx app "check --feature" ["check","--feature=opt=true"] "1 file ok" >>
      passes ctx app "run --feature" ["run","--feature=opt=true"] "opt 41" >>
      passes ctx app "build --feature" ["build","--feature=opt=true"] "fpr build:" >>
      passes ctx app "describe --feature" ["describe","--json","--feature=opt=true"] "\"extraRoots\": [\"{app}/opt\", \"{app}/extra\"]" >>
      refuses ctx app "undeclared feature (describe)" ["describe","--feature=ghost=true"] "declares no feature `ghost`" >>
      refuses ctx app "undeclared feature (check)" ["check","--feature=ghost=true"] "declares no feature `ghost`" >>
      refuses ctx app "undeclared feature (run)" ["run","--feature=ghost=true"] "declares no feature `ghost`" >>
      refuses ctx app "feature value" ["describe","--feature=opt=maybe"] "must be NAME=true or NAME=false";
  # a test resolves a root, an alias and a feature's module as check does
  _ = put "{app}/tests/roots.fpr" "Ui = use \"ui\".\nE = use \"ex\".\nO = use \"optmod\".\nmain = print \"\{Ui.title\} \{E.x + O.o\}\".\n" >>
      passes ctx app "test --feature" ["test","-v","--feature=opt=true"] "vendor-ui 48" >>
      fails ctx app "test without the feature" ["test"] "0 passed, 1 failed" >>
      sys "" ["rm","-f","{app}/tests/roots.fpr"];
  # a cross target names the machine in the flags the editor checks with
  _ = put "{app}/fpr.toml" (manifest version "[target]\nname = \"linux-riscv64\"\n" good) >>
      passes ctx app "cross flags" ["describe","--json"] "\"flags\": [\"--system=posix\", \"--target=rv64\"]";
  # an alias stays inside the project and cannot take a toolchain root's name
  _ = put "{app}/fpr.toml" (manifest version "" "ui = \"../../etc\"") >>
      refuses ctx app "alias outside the project" ["describe"] "must be a relative path inside the project" >>
      put "{app}/fpr.toml" (manifest version "" "std = \"vendor/ui\"") >>
      refuses ctx app "alias named std" ["check"] "alias `std` in [aliases] cannot be used";
  # --write leaves the description and no temporary file beside it
  put "{app}/fpr.toml" (manifest version "" good) >>
  passes ctx app "describe --write" ["describe","--write"] "demo 0.1.0" >>
  expect "published" (H.isFile "{app}/.fpr/project-description.json" and not (H.isFile "{app}/.fpr/project-description.json.tmp")) "" >>
  print "Project description checks passed".
