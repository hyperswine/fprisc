# Typed actor handles (docs/2026-12-13-TYPED-ACTORS-T3.md, -T4.md):
# - every std module compiles in one program
# - programs written with std/typedactor, and the std services, print what they
#   are expected to
# - what the types are for: a message of the wrong type, a bare Int, a mailbox
#   that is not the actor's own, a Self in a message and a received linear value
#   used twice are refused, by fpr and by Sol
# - errors in code of the old style end with what to write
# - a message type as a value (`@Query.mailbox`): two declarations that say the
#   same agree, one that does not is named, a type with parameters is refused
H = use "helpers".
bare = ["tangnano20k/fat","tangnano20k/pin76","tangnano20k/sd"].
modules root = List.concat (List.map (fn row -> case String.split 9 row of
    name :: layer :: _ -> if String.startsWith "#" name or name == "" or List.has name bare then [] else [(name, layer)]
  | _ -> []) (String.lines (readPath "{root}/std/layers.tsv"))).
writeSource path text = case H.writeFile path (unwrap (Utf8.encode text)) of Ok _ -> Unit | Err why -> error "typed-handles: {path}: {why}".

fpr root work args =
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ("{root}/fpr" :: args) env 900000;
  (code, out, err).

# one program that uses every module
stdCompiles root work =
  uses = List.map (fn m -> (name, layer) = m; "M_{String.replace "/" "_" name} = use \"std/{name}\".\n") (modules root);
  src = "{work}/all.fpr";
  writeSource src "profile extbase.\n{String.join "" uses}main = print \"std\".\n";
  (code, out, err) = fpr root work ["build",src,"-o","{work}/all"];
  if code == 0 then List.len uses else error "typed-handles: std does not compile\n{out}{err}".

printsExpected root work name =
  exe = "{work}/{name}";
  (code, out, err) = fpr root work ["build","{root}/tests/std/{name}.fpr","-o",exe];
  _ = (if code == 0 then Unit else error "typed-handles: {name}\n{out}{err}");
  ProcessResult rc ro re = H.call [exe,"{work}/{name}.data"] [("FPR_HOME",root)] 120000;
  if rc == 0 and ro == readPath "{root}/tests/std/{name}.expected" then name else error "typed-handles: {name} exit {rc}\n{ro}{re}".

# (name, program, what the message says)
refused = [
  ("capture", "owner : Self Int -> Unit .\nowner parent = child = spawn (fn mine -> print (receive parent + 1)); Unit.\nmain = _ = spawn owner; Unit.\n", "actor closure captures parent"),
  ("local-capture", "owner : Self Int -> Unit .\nowner parent = f mine = print (receive parent + 1); g = f; child = spawnOn 0 g; Unit.\nmain = _ = spawn owner; Unit.\n", "actor closure captures parent"),
  ("send-closure", "owner : Self Int -> Unit .\nowner parent = a = spawn (fn mine -> f = receive mine; print (f 1)); _ = send a (fn x -> receive parent + x); Unit.\nmain = _ = spawn owner; Unit.\n", "actor closure captures parent"),
  ("wrong-message", "main = a = spawn (fn self -> print (receive self + 1)); _ = send a \"x\"; Unit.\n", "I expected `Int` for argument 2 of `send`, but it has type `String`."),
  ("int-handle", "hear : Int -> Unit.\nhear a = _ = send a 1; Unit.\nmain = hear (myself 0).\n", "argument 1 of `hear`, but it has type `Me`"),
  ("not-my-mailbox", "main = a = spawn (fn self -> print (receive self + 1)); print (receive a + 1).\n", "I expected `Self Int` for argument 1 of `receive`, but it has type `Actor Int`."),
  ("old-style", "main = me = myself 0; _ = send me 1; print (receive me + 1).\n", "note: actor handles are typed"),
  ("self-sent", "Give = Type (Give (Self Int) | Other).\nmain = b = spawn (fn self -> case receive self of Give s -> print (receive s + 1) | Other -> Unit); _ = spawn (fn self -> _ = send b (Give self); print (receive self + 1)); Unit.\n", "holds a Self"),
  ("type-parameters", "T = use \"std/typedactor\".\nBox a = Type (Put a | Take).\nmain = print (T.mailboxName @Box.mailbox).\n", "has type parameters"),
  ("linear-twice", "twice : Self (Vector 1 Int) -> Unit.\ntwice self = v = receive self; _ = Vector.Lin.free v; Vector.Lin.free v.\nmain = a = spawn twice; _ = sendLinear a (Vector.Lin.fromList [1]); Unit.\n", "linear variable 'v' used 2 time(s)")].
isRefused root work c =
  (name, text, want) = c;
  src = "{work}/{name}.fpr";
  writeSource src text;
  (code, out, err) = fpr root work ["check",src];
  if code != 0 and String.contains want "{out}{err}" then name else error "typed-handles: {name} was not refused: exit {code}\n{out}{err}".

# the same refusals from Sol
solRefused = [
  ("capture", "owner : Self Int -> Unit .\nowner parent = child = spawn (fn mine -> print (receive parent + 1)); Unit.\n> _ = spawn owner; Unit.\n", "actor closure captures parent"),
  ("local-capture", "owner : Self Int -> Unit .\nowner parent = f mine = print (receive parent + 1); g = f; child = spawnOn 0 g; Unit.\n> _ = spawn owner; Unit.\n", "actor closure captures parent"),
  ("send-closure", "owner : Self Int -> Unit .\nowner parent = a = spawn (fn mine -> f = receive mine; print (f 1)); _ = send a (fn x -> receive parent + x); Unit.\n> _ = spawn owner; Unit.\n", "actor closure captures parent"),
  ("wrong-message", "> a = spawn (fn self -> print (receive self + 1)); _ = send a \"x\"; Unit.\n", "I expected `Int` for argument 2 of `send`, but it has type `String`."),
  ("old-style", "f u = me = myself 0; _ = send me 1; print (receive me + 1).\n> f 0.\n", "note: actor handles are typed"),
  ("self-sent", "f u = b = spawn (fn self -> print (receive (receive self) + 1)); _ = spawn (fn self -> _ = send b self; print (receive self + 1)); Unit.\n> f 0.\n", "holds a Self")].
# a script may define a name the builtins have: its own definition is meant, in a
# definition and in a statement
ownSend = "send : String -> Result Unit String.\nsend name = (_ = print \"own \{name}\"; Ok Unit).\nreceive : Vector 1 Int -> Vector 1 Int.\nreceive v = v.\nf x = send x.\n> f \"a\".\n> send \"b\".\n".
ownNames root work =
  src = "{work}/own.sol"; _ = writeSource src ownSend;
  (code, out, err) = fpr root work ["sol",src];
  if code == 0 and String.contains "own a" out and String.contains "own b" out then Unit else error "typed-handles: a script's own send: exit {code}\n{out}{err}".
solIsRefused root work c =
  (name, text, want) = c; src = "{work}/{name}.sol"; _ = writeSource src text;
  (code, out, err) = fpr root work ["sol","--check",src];
  if code != 0 and String.contains want "{out}{err}" then name else error "typed-handles: {name}.sol was not refused: exit {code}\n{out}{err}".

# three modules declare a Query: here and there the same, and one with another field
witness root work =
  decl = fn field -> "profile base.\nInner = Type (Leaf | Node Inner {field} Inner).\nQuery = Type (Get Inner (Reply Int) | Stop).\n";
  writeSource "{work}/here.fpr" (decl "Int");
  writeSource "{work}/there.fpr" (decl "Int");
  writeSource "{work}/other.fpr" (decl "String");
  text = "Here = use \"here\".\nThere = use \"there\".\nOther = use \"other\".\nT = use \"std/typedactor\".\nsay r = case r of Ok _ -> \"ok\" | Err why -> why.\nmain = a = T.start (fn self -> case T.take self of Here.Get _ to -> T.reply to 1 | Here.Stop -> Ok Unit); w = T.register @Here.Query.mailbox a; _ = print (say (T.check @There.Query.mailbox w)); print (say (T.check @Other.Query.mailbox w)).\n";
  want = "ok\nactor accepts another Query: its constructors differ\n";
  writeSource "{work}/witness.fpr" text;
  (code, out, err) = fpr root work ["build","{work}/witness.fpr","-o","{work}/witness"];
  _ = (if code == 0 then Unit else error "typed-handles: witness\n{out}{err}");
  ProcessResult rc ro re = H.call ["{work}/witness"] [("FPR_HOME",root)] 120000;
  _ = (if rc == 0 and ro == want then Unit else error "typed-handles: witness exit {rc}\n{ro}{re}");
  writeSource "{work}/witness.sol" "{String.replace "main = a" "f u = a" text}> f 0.\n";
  (sc, so, se) = fpr root work ["sol","{work}/witness.sol"];
  if sc == 0 and String.contains want so then Unit else error "typed-handles: witness.sol exit {sc}\n{so}{se}".

# A local callback may receive on its owner. Workers may capture the address
# evaluated by the parent, and a shadowing parameter is a new mailbox.
boundaries root work =
  good = "{work}/own.fpr"; hidden = "{work}/hidden.sol";
  _ = writeSource good "T = use \"std/typedactor\".\nworker : Actor Int -> Self Int -> Unit .\nworker a mine = _ = T.tell a (receive mine); Unit.\nowner : Self Int -> Unit .\nowner parent =\n  local n = receive parent + n;\n  a = T.address parent;\n  _ = spawn (worker (T.address parent));\n  _ = spawn (fn parent -> _ = T.tell a (receive parent); Unit);\n  print (local 1).\nmain = _ = spawn owner; Unit.\n";
  (code,out,err) = fpr root work ["check",good];
  _ = if code == 0 then Unit else error "valid captures: {out}{err}";
  # The generic launch function erases the relationship between the argument
  # and the child's closure. The runtime must refuse even a zero-timeout read.
  _ = writeSource hidden "T = use \"std/typedactor\".\nlaunch work = spawn (fn mine -> work Unit).\nowner : Self Int -> Unit .\nowner parent =\n  child = launch (fn _ -> receiveUntil parent 0);\n  print (receiveFromRes parent child).\n> T.withMailbox owner.\n";
  (rc,ro,re) = fpr root work ["sol",hidden];
  if rc == 0 and String.contains "not the current actor's handle" re and String.contains "dead actor" ro
    then Unit else error "hidden Self was not rejected: {ro}{re}".

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-typed-handles";
  boundaries root work;
  n = stdCompiles root work;
  same = List.map (printsExpected root work) ["typedactor","store","storewire","durable"];
  witness root work;
  no = List.map (isRefused root work) refused;
  ownNames root work;
  noSol = List.map (solIsRefused root work) solRefused;
  print "typed handles: {n} std modules compile; expected output {String.join ", " same}; refused {String.join ", " no}; by Sol {String.join ", " noSol} PASS".
>! main Unit.
