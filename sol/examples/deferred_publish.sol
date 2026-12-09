# Deferred work (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, sections 12.4 and 14).
#
# A `>` statement is a transaction: it may be re-run on a conflict, so it may
# not do anything now that cannot be taken back. An upload cannot be taken
# back. Declared `deferred`, it lands after the statement commits instead,
# and only if it commits. The statement stays a transaction.
#
#   sol sol/examples/deferred_publish.sol
#   sol --dry-run sol/examples/deferred_publish.sol     # commits and uploads nothing

profile sol, effects.
Release = Effect {
  # happens at once: only a `>!` statement may reach a handler that does it
  upload : String -> Result Unit String | irreversible,
  # lands after the commit: its result is not known inside the statement
  uploadLater : String -> Deferred (Result Unit String) | deferred
}.

# Build, then publish. The result of the upload is opaque here.
release : String -> Deferred (Result Unit String) | effect Release, IO.
release name =
  _ = print "built {name}";
  perform Release.uploadLater name.

send : String -> Result Unit String.
send name = (_ = print "uploading {name}"; Ok Unit).

# The live handlers. `Defer.run` queues the upload; it does not run it.
onLive : (Unit -> a | effect Release) -> a | effect IO.
onLive k = handle
    Release.upload name -> send name
  | Release.uploadLater name -> Defer.run "upload {name}" (fn _ -> send name)
  in { k Unit }.

# Handlers that touch nothing. `Plan.record` notes the step and answers the
# stand-in written beside it; `Defer.done` is a deferred value already known.
onPaper : (Unit -> a | effect Release) -> a | effect IO.
onPaper k = handle
    Release.upload name -> Plan.record "upload {name}" (Ok Unit)
  | Release.uploadLater name -> Defer.done (Plan.record "upload {name} (after the commit)" (Ok Unit))
  in { k Unit }.

sent = > onLive (fn _ -> release "index.json").

# A later statement runs after the commit and the upload, so it may read the value.
> print (case Defer.value sent of Ok _ -> "published" | Err why -> "failed: {why}").

rehearsed = > onPaper (fn _ -> release "notes.txt").

> print (case Defer.value rehearsed of Ok _ -> "rehearsed" | Err why -> "failed: {why}").
