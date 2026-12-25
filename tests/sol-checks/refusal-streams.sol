# Intent: a refusal goes to standard error, exits 1 and leaves standard output
# empty, whichever command meets it (v1.0 semantics §7, audit N2). Standard output
# is for results: a program's own output and the reports a flag asks for. Up to
# 0.24 `fpr compile` printed most refusals there, below the notes it had already
# printed, so a pipeline read them as its result and `2>log` lost them.
#
# `fpr compile` runs on every refused program of tests/conformance, then on one
# program for each checker phase that suite has no case for. The other commands
# that take a program get one refusal each; conformance.sol holds the rule for
# `fpr build` and `fpr sol --check` on the whole suite.
H = use "helpers".
stem p = String.slice p 0 (String.len p - 8).
# (label, source, flags, what the refusal says)
phases bad = [
  ("typed-hole", "main = print (1 + ?x).\n", [], "TYPED HOLES"),
  # it named the wrong thing until 0.25: an element type that nothing says
  ("vector-layout", "f : Int -> String.\nf x = \"\{(Vector.Lin.toList (Vector.Lin.filter (fn c -> True) (Vector.Lin.fromList (error \"none\"))))}\".\nmain = print (f 3).\n", [], "vector output layout is ambiguous at this entry"),
  ("path-literal", "Tree = Type (Leaf | Node Tree Tree).\nmain = c = @Tree; print 1.\n", [], "PATH LITERALS"),
  ("privileged", "main = print (nodeGet 1 2 3).\n", [], "PRIVILEGED BUILTINS"),
  ("view-purity", "profile extbase.\nGame = use \"std/game\".\nM = use \"std/mvu\".\nview m = _ = print m; Game.layers \"\" \"\".\nmain = _ = Game.app (fn f -> (0, M.none)) (fn msg m -> (m, M.none)) (fn m -> []) view; print 1.\n", [], "VIEW PURITY"),
  ("cost", "slow : Int -> Int | work slow <= 1.\nslow n = n + n + n + n.\nmain = print (slow 3).\n", [], "COST: ERRORS"),
  ("manifest", "main = print 1.\n", ["--manifest={bad}"], "MANIFEST: ERROR")].
compileJob root env work label src flags =
  (label, List.concat [["{root}/fpr","compile","--system=posix"], flags, [src,"{work}/{label}.s"]], work, env, 120000).
judge ((_, want), (label, code, out, err)) =
  if code != 1 then _ = print "FAIL {label}: exit {code}, want 1\n{out}{err}"; [label]
  else if out != "" then _ = print "FAIL {label}: the refusal is on standard output\n{out}"; [label]
  else if not (String.contains want err) then _ = print "FAIL {label}: standard error lacks \"{want}\"\n{err}"; [label]
  else [].
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-refusal-streams"; dir = "{root}/tests/conformance";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  write = (fn name text -> path = "{work}/{name}"; _ = H.writeFile path (unwrap (Utf8.encode text)); path);
  names = List.map stem (List.filter (fn n -> String.endsWith ".refused" n) (ls dir));
  _ = (if names == [] then error "no refused programs in {dir}" else Unit);
  suite = List.map (fn n -> (compileJob root env work n "{dir}/{n}.fpr" [], String.trim (readPath "{dir}/{n}.refused"))) names;
  bad = write "bad.fprt" "ns_per_op fast\n";
  more = List.map (fn p -> (label, text, flags, want) = p; (compileJob root env work label (write "{label}.fpr" text) flags, want)) (phases bad);
  # a linearity refusal: the phase with the most cases that went to standard output
  twice = write "twice.fpr" "Box = Type 1 (Box Int).\nunbox w = case w of Box n -> n.\nmain = b = Box 3; print (unbox b + unbox b).\n";
  machine = "{root}/tests/wcet/manifests/rv32imac-27mhz.json";
  commands = List.map (fn p -> (command, flags) = p; ((command, List.concat [["{root}/fpr",command], flags, [twice]], work, env, 120000), "LINEARITY"))
    [("check",[]),("run",[]),("sol",[]),("commit",[]),("publish",[]),("wcet",["--target-manifest={machine}"])];
  outside = write "outside.fpr" "signed : Int -> Int.\nsigned n = print n; n + 1.\nmain = print (signed 1).\n";
  std = (("stdcheck", ["{root}/fpr","stdcheck",outside], work, env, 120000), "stdcheck: FAILED");
  cases = List.concat [suite, more, commands, [std]];
  results = H.parallel (H.cpus Unit) (List.map (fn c -> (job, _) = c; job) cases);
  failed = List.concat (List.map judge (List.zip cases results));
  _ = print "refusal-streams: {List.len cases} refusals, {List.len failed} failed";
  H.settle "refusal-streams" root failed.
>! main Unit.
