# Typed actor handles (FPR_TYPED_ACTORS=1, phase T2 of the typed actors
# proposal; docs/2026-12-13-TYPED-ACTORS-T2.md):
# - every std module compiles under the typed table
# - programs written with std/typedactor, and the std services, print the same
#   bytes under both tables
# - what the typed table is for: a message of the wrong type, a bare Int and a
#   mailbox that is not the actor's own are refused, and a pass remembered
#   without the flag is not reused with it
# - the modules that still say Int (compiler/Infer/Handles.hs) exist, and each
#   gives its reason
H = use "helpers".
bare = ["tangnano20k/fat","tangnano20k/pin76","tangnano20k/sd"].
modules root = List.concat (List.map (fn row -> case Str.split 9 row of
    name :: layer :: _ -> if Str.startsWith "#" name or name == "" or List.has name bare then [] else [(name, layer)]
  | _ -> []) (Str.lines (readPath "{root}/std/layers.tsv"))).
writeSource path text = case H.writeFile path (unwrap (Utf8.encode text)) of Ok _ -> Unit | Err why -> error "typed-handles: {path}: {why}".

fpr root work flag args =
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_TYPED_ACTORS",flag)];
  ProcessResult code out err = H.call ("{root}/fpr" :: args) env 900000;
  (code, out, err).

# one program that uses every module
stdCompiles root work =
  uses = List.map (fn m -> (name, layer) = m; "M_{Str.replace "/" "_" name} = use \"std/{name}\".\n") (modules root);
  src = "{work}/all.fpr";
  _ = writeSource src "profile extbase.\n{Str.join "" uses}main = print \"std\".\n";
  (code, out, err) = fpr root work "1" ["build",src,"-o","{work}/all"];
  if code == 0 then List.len uses else error "typed-handles: std does not compile under the typed table\n{out}{err}".

sameBothTables root work name =
  runs = List.map (fn flag ->
    exe = "{work}/{name}{flag}";
    (code, out, err) = fpr root work flag ["build","{root}/tests/std/{name}.fpr","-o",exe];
    _ = (if code == 0 then Unit else error "typed-handles: {name} [{flag}]\n{out}{err}");
    ProcessResult rc ro re = H.call [exe,"{work}/{name}{flag}.data"] [("FPR_HOME",root)] 120000;
    if rc == 0 then ro else error "typed-handles: {name} [{flag}] exit {rc}\n{ro}{re}") ["0","1"];
  if List.all (fn out -> out == readPath "{root}/tests/std/{name}.expected") runs then name
  else error "typed-handles: {name} prints {runs}".

# (name, program, what the message says with the flag, whether it passes without)
refused = [
  ("wrong-message", "main = a = spawn (fn self -> print (receive self + 1)); _ = send a \"x\"; Unit.\n", "cannot unify Int with String", True),
  ("int-handle", "hear : Int -> Unit.\nhear a = _ = send a 1; Unit.\nmain = hear (myself 0).\n", "cannot unify", True),
  ("not-my-mailbox", "main = a = spawn (fn self -> print (receive self + 1)); print (receive a + 1).\n", "cannot unify", True)].
isRefused root work c =
  (name, text, want, plain) = c;
  src = "{work}/{name}.fpr";
  _ = writeSource src text;
  # first without the flag, so that its pass is remembered
  (before, _, _) = fpr root work "0" ["check",src];
  (code, out, err) = fpr root work "1" ["check",src];
  _ = (if (before == 0) == plain then Unit else error "typed-handles: {name} without the flag: exit {before}");
  if code != 0 and Str.contains want "{out}{err}" then name else error "typed-handles: {name} was not refused: exit {code}\n{out}{err}".

# the rows of intHandleModules: ("name", "reason")
census root =
  text = readPath "{root}/compiler/Infer/Handles.hs";
  # the table below the list starts its rows the same way
  table = Str.slice text 0 (Str.indexOf "-- the prelude part the flag adds" text);
  rows = List.filter (fn l -> Str.startsWith "[ (\"" l or Str.startsWith "(\"" l) (List.map Str.trim (Str.lines table));
  parts = List.map (fn l -> Str.split 34 l) rows;
  List.map (fn p -> case p of
      _ :: name :: _ :: why :: _ ->
        _ = (if exists "{root}/std/{name}.fpr" then Unit else error "typed-handles: {name} is listed and is not a std module");
        if Str.len why > 20 then name else error "typed-handles: {name} is listed without a reason"
    | _ -> error "typed-handles: cannot read the list") parts.

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-typed-handles";
  listed = census root;
  _ = (if List.len listed == 0 then error "typed-handles: no listed modules found" else Unit);
  n = stdCompiles root work;
  same = List.map (sameBothTables root work) ["typedactor","store","storewire","durable"];
  no = List.map (isRefused root work) refused;
  print "typed handles: {n} std modules compile, {List.len listed} still on Int ({Str.join ", " listed}); same output {Str.join ", " same}; refused {Str.join ", " no} PASS".
>! main Unit.
