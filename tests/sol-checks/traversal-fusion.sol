# Compile a map with an observable callback. Inspect only main, since the
# module table keeps unused range workers alive as well.
H = use "helpers".
probe root work label lib fused =
  src = "{work}/{label}.fpr";
  _ = H.writeFile src (unwrap (Utf8.encode ("L = use \"{lib}\".\n" +
    "logIt i = _ = print i; i.\nmain = print (L.map logIt (L.range 1 3)).\n")));
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix",src,"{work}/{label}.s"]
    (("FPR_TYPED_IR","dump") :: env) 120000;
  dump = out + err;
  at = String.indexOf "typed-ir: | fn main " dump;
  _ = (if code != 0 or at < 0 then error "{label}: no main in dump {dump}" else Unit);
  rest = String.slice dump (at + 16) (String.len dump);
  next = String.indexOf "typed-ir: | fn " rest;
  body = if next < 0 then rest else String.slice rest 0 next;
  _ = (if String.contains "call rangeGo@" body == fused then error "{label}: unexpected range materialization {body}" else Unit);
  ProcessResult status stdout stderr = H.call ["{root}/fpr","run",src] env 120000;
  if status == 0 and stdout == "1\n2\n3\n[1, 2, 3]\n" then Unit else error "{label}: {stdout}{stderr}".
>! root = H.root Unit;
  work = tempDir "traversal-fusion";
  text = readPath "{root}/std/list.fpr";
  prefix = String.slice text 0 (String.indexOf "# `map (fn x -> if p x" text);
  source = String.replace " = use \"" " = use \"std/" prefix;
  fake = String.replace "f i :: acc" "f (i + 1) :: acc" source;
  _ = (if source == fake then error "missing forward worker" else Unit);
  _ = H.writeFile "{work}/copy.fpr" (unwrap (Utf8.encode source));
  _ = H.writeFile "{work}/fake.fpr" (unwrap (Utf8.encode fake));
  _ = probe root work "forward" "std/list" True;
  _ = probe root work "equivalent" "copy" True;
  _ = probe root work "lookalike" "fake" False;
  print "forward range fusion and lookalike refusal PASS".
