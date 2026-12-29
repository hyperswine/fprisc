# Intent: check the actor boundary in both front ends and both runtimes.
H = use "helpers".
probe ctx mode name src want =
  (root, work) = ctx;
  suffix = if mode == "sol" then "sol" else "fpr";
  path = "{work}/{name}.{suffix}";
  _ = H.writeFile path (unwrap (Utf8.encode src));
  ProcessResult c o e = H.call ["{root}/fpr",mode,path] [("FPR_HOME",root),("XDG_CACHE_HOME",work),("SOL_CACHE_DIR",work)] 60000;
  if (if want == "" then c == 0 else c != 0 and String.contains want e) then Unit
  else error "{name} {mode} expected '{want}', exit {c}\n{o}{e}".
lib = "T = use \"std/typedactor\".\n".
both ctx name src want =
  probe ctx "check" name "{lib}{src}\nmain = Unit." want >>
  probe ctx "sol" name "{lib}{src}\n> print 1." want.
mail ctx name body =
  why = "already has a typed mailbox";
  probe ctx "run" name "{lib}main = {body}." why >>
  probe ctx "sol" name "{lib}>! {body}." why.
>! ctx = (H.root Unit,tempDir "actor-safety");
  _ = both ctx "actor" "bad n = Handle.toActor n." "bad is unsafe" >>
      both ctx "self" "bad n = Handle.toSelf n." "bad is unsafe" >>
      both ctx "reply" "bad n = Handle.toReply (n,n,n)." "bad is unsafe" >>
      both ctx "await" "bad me = Handle.await me." "bad is unsafe" >>
      both ctx "untyped" "bad who = T.untyped who." "bad is unsafe" >>
      both ctx "ask" "Query = Type (Read (Reply Int)).\nreadValue : Actor Query -> Int .\nreadValue a = ask (T.current Unit) a Read." "" >>
      both ctx "alias" "bad = T.untyped." "bad is unsafe";
  _ = both ctx "caller" "bad : Reply Int -> Result Unit String .\nbad r = (who,to) = T.caller r; T.reply to \"wrong\"." "The signature of `bad` says `Reply Int -> Result Unit String`, but its definition has type `Reply String";
  _ = both ctx "explicit" "cast : unsafe AnyActor -> Actor Int .\ncast who = T.untyped who." "" >>
      both ctx "restore" "bad : Reply Int -> Result Unit String .\nbad r = case T.later r of T.Later f -> T.reply (T.now (T.Later f)) \"wrong\"." "The signature of `bad` says `Reply Int -> Result Unit String`, but its definition has type `Reply String" >>
      mail ctx "nested" "T.withMailbox (fn _ -> T.withMailbox (fn _ -> print 2))";
  _ = mail ctx "again" "_ = T.withMailbox (fn _ -> print 1); T.withMailbox (fn _ -> print 2)";
  print "actor safety: PASS".
