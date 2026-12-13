# Typed actor handles (phase T3 of the typed actors proposal;
# docs/2026-12-13-TYPED-ACTORS-T3.md), the default, against the Int handles
# FPR_UNTYPED_ACTORS=1 keeps for one release:
# - every std module compiles under the typed table
# - programs written with std/typedactor, and the std services, print the same
#   bytes under both tables
# - what the typed table is for: a message of the wrong type, a bare Int, a
#   mailbox that is not the actor's own, a Self in a message and a received
#   linear value used twice are refused, by fpr and by Sol, and a pass
#   remembered under the Int table is not reused under the typed one
# - errors in code of the old style end with what to write
# - the modules that still say Int (compiler/Infer/Handles.hs) exist, and each
#   gives its reason, and each also checks as a program of its own
H = use "helpers".
bare = ["tangnano20k/fat","tangnano20k/pin76","tangnano20k/sd"].
modules root = List.concat (List.map (fn row -> case Str.split 9 row of
    name :: layer :: _ -> if Str.startsWith "#" name or name == "" or List.has name bare then [] else [(name, layer)]
  | _ -> []) (Str.lines (readPath "{root}/std/layers.tsv"))).
writeSource path text = case H.writeFile path (unwrap (Utf8.encode text)) of Ok _ -> Unit | Err why -> error "typed-handles: {path}: {why}".

fpr root work untyped args =
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_UNTYPED_ACTORS",untyped)];
  ProcessResult code out err = H.call ("{root}/fpr" :: args) env 900000;
  (code, out, err).

# one program that uses every module
stdCompiles root work =
  uses = List.map (fn m -> (name, layer) = m; "M_{Str.replace "/" "_" name} = use \"std/{name}\".\n") (modules root);
  src = "{work}/all.fpr";
  _ = writeSource src "profile extbase.\n{Str.join "" uses}main = print \"std\".\n";
  (code, out, err) = fpr root work "" ["build",src,"-o","{work}/all"];
  if code == 0 then List.len uses else error "typed-handles: std does not compile under the typed table\n{out}{err}".

sameBothTables root work name =
  runs = List.map (fn untyped ->
    exe = "{work}/{name}{untyped}";
    (code, out, err) = fpr root work untyped ["build","{root}/tests/std/{name}.fpr","-o",exe];
    _ = (if code == 0 then Unit else error "typed-handles: {name} [{untyped}]\n{out}{err}");
    ProcessResult rc ro re = H.call [exe,"{work}/{name}{untyped}.data"] [("FPR_HOME",root)] 120000;
    if rc == 0 then ro else error "typed-handles: {name} [{untyped}] exit {rc}\n{ro}{re}") ["1",""];
  if List.all (fn out -> out == readPath "{root}/tests/std/{name}.expected") runs then name
  else error "typed-handles: {name} prints {runs}".

# (name, program, what the message says, whether the Int table passes it)
refused = [
  ("wrong-message", "main = a = spawn (fn self -> print (receive self + 1)); _ = send a \"x\"; Unit.\n", "cannot unify Int with String", True),
  ("int-handle", "hear : Int -> Unit.\nhear a = _ = send a 1; Unit.\nmain = hear (myself 0).\n", "cannot unify", True),
  ("not-my-mailbox", "main = a = spawn (fn self -> print (receive self + 1)); print (receive a + 1).\n", "cannot unify", True),
  ("old-style", "main = me = myself 0; _ = send me 1; print (receive me + 1).\n", "FPR_UNTYPED_ACTORS=1 accepts Int handles", True),
  ("self-sent", "Give = Type (Give (Self Int) | Other).\nmain = b = spawn (fn self -> case receive self of Give s -> print (receive s + 1) | Other -> Unit); _ = spawn (fn self -> _ = send b (Give self); print (receive self + 1)); Unit.\n", "holds a Self", False),
  ("linear-twice", "twice : Self (Vector 1 Int) -> Unit.\ntwice self = v = receive self; _ = Vector.Lin.free v; Vector.Lin.free v.\nmain = a = spawn twice; _ = sendLinear a (Vector.Lin.fromList [1]); Unit.\n", "linear variable 'v' used 2 time(s)", False)].
isRefused root work c =
  (name, text, want, plain) = c;
  src = "{work}/{name}.fpr";
  _ = writeSource src text;
  # first under the Int table, so that its pass is remembered
  (before, _, _) = fpr root work "1" ["check",src];
  (code, out, err) = fpr root work "" ["check",src];
  _ = (if (before == 0) == plain then Unit else error "typed-handles: {name} under the Int table: exit {before}");
  if code != 0 and Str.contains want "{out}{err}" then name else error "typed-handles: {name} was not refused: exit {code}\n{out}{err}".

# the same refusals from Sol
solRefused = [("wrong-message", "> a = spawn (fn self -> print (receive self + 1)); _ = send a \"x\"; Unit.\n", "cannot unify Int with String"),
  ("old-style", "f u = me = myself 0; _ = send me 1; print (receive me + 1).\n> f 0.\n", "FPR_UNTYPED_ACTORS=1 accepts Int handles"),
  ("self-sent", "f u = b = spawn (fn self -> print (receive (receive self) + 1)); _ = spawn (fn self -> _ = send b self; print (receive self + 1)); Unit.\n> f 0.\n", "holds a Self")].
# a script may define a name the builtins have: its own definition is meant, in a
# definition and in a statement
ownSend = "send : String -> Result Unit String.\nsend name = (_ = print \"own \{name}\"; Ok Unit).\nreceive : Vector 1 Int -> Vector 1 Int.\nreceive v = v.\nf x = send x.\n> f \"a\".\n> send \"b\".\n".
ownNames root work =
  src = "{work}/own.sol"; _ = writeSource src ownSend;
  (code, out, err) = fpr root work "" ["sol",src];
  if code == 0 and Str.contains "own a" out and Str.contains "own b" out then Unit else error "typed-handles: a script's own send: exit {code}\n{out}{err}".
solIsRefused root work c =
  (name, text, want) = c; src = "{work}/{name}.sol"; _ = writeSource src text;
  (code, out, err) = fpr root work "" ["sol","--check",src];
  if code != 0 and Str.contains want "{out}{err}" then name else error "typed-handles: {name}.sol was not refused: exit {code}\n{out}{err}".

# the rows of intHandleModules: ("name", "reason")
census root =
  text = readPath "{root}/compiler/Infer/Handles.hs";
  # the table below the list starts its rows the same way
  table = Str.slice text 0 (Str.indexOf "-- What to say once" text);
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
  _ = List.map (fn m -> (code, out, err) = fpr root work "" ["check","{root}/std/{m}.fpr"];
    if code == 0 then Unit else error "typed-handles: fpr check std/{m}.fpr\n{out}{err}") listed;
  n = stdCompiles root work;
  same = List.map (sameBothTables root work) ["typedactor","store","storewire","durable"];
  no = List.map (isRefused root work) refused;
  _ = ownNames root work;
  noSol = List.map (solIsRefused root work) solRefused;
  print "typed handles: {n} std modules compile, {List.len listed} still on Int ({Str.join ", " listed}); same output {Str.join ", " same}; refused {Str.join ", " no}; by Sol {Str.join ", " noSol} PASS".
>! main Unit.
