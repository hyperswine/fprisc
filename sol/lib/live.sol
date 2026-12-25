# sol/lib/live.sol -- Live: a server-driven UI, run by Sol. std/live's names,
# argument orders and meaning, on the VM's own server.
#
#   Live = use "std/live".
#   Mvu = use "std/mvu".
#   >! Mvu.run (Live.driver (Live.routed config spec)) (Live.application spec).
#
# Intent: one app, two ways to run it. `fpr sol app.fpr` runs it at once, while
# it is being written; `fpr build app.fpr` compiles the same source. std/live
# is made of actors over sockets, which Sol does not have, so a program Sol runs
# gets this file for `use "std/live"` (sol-vm/Sol/Mod.hs, `standIns`). What an
# app or a page can observe is decided by the modules both servers use:
# std/mvu (a turn), std/livewire (the page, the frames, the journal),
# std/livefields (durable fields) and std/kvlines (the store's lines, which are
# std/kvlog's, so either server opens the other's store). std/live.fpr's header
# says what each name means. Sockets, threads and timers are in
# sol-vm/Sol/WebLive.hs, under `View.liveApp`.
#
# Not here, so an app that uses one is refused by name: the commands Append and
# Put (their journal and store are native handles), `handlers` and WithReads
# (they are given the native connection), withClientInit, and the durableOpen
# family. `watch`, `rebuild` and `restart` must be empty: Sol runs the source, so
# starting it again is the rebuild.

Core = use "std/mvu".
W = use "std/livewire".
DF = use "std/livefields".
KL = use "std/kvlines".
Wi = use "std/wire".
Enc = use "std/encoding".
G = use "std/view".
J = use "std/json".
L = use "std/list".
M = use "std/sortedmap".
O = use "std/option".
Ord = use "std/order".
S = use "std/string".
Ht = use "http".

# ---- the app's vocabulary (std/live's) ------------------------------------------
Ev msg = Type (Msg Int msg | Joined Int | Left Int | Refused Int String).
# WriteFile, Now and Took are performed in the turn, before anyone sees the change
Cmd msg = Type (After Int msg | Run (Unit -> msg) | Latest String Int (Unit -> msg) | Cancel String
              | Navigate Int String | Visit Int String | Emit Int String String | Quit
              | WriteFile String String (Result Unit String -> msg) | Now (Int -> msg) | Took (Int -> msg)).
Sub msg = Type (Every Int msg | SyncClientState Int msg).

setClient sid kvs = Emit sid "locals" (W.localsText kvs).
askPiece sid at = Emit sid "upload" (str at).
sessionGet sidOf mk sid xs = W.sessionGet sidOf mk sid xs.
sessionPut sidOf s xs = W.sessionPut sidOf s xs.
sessionDrop sidOf sid xs = W.sessionDrop sidOf sid xs.

# an HTTP request as a command: the reply (or why there was none) becomes a
# message. sol/lib/http.sol's limits hold: 30 s, and 1 MiB of answer
http req toMsg = Run (fn u -> toMsg (request req)).
request req = case Utf8.encode req.body of
    Err why -> Err why
  | Ok body -> (case Http.request Ht.defaultOptions (HttpRequest req.method req.url req.headers body) of
        Err (HttpError _ _ why) -> Err why
      | Ok (HttpResponse status headers bytes) -> (case Utf8.decode bytes of
            Ok text -> Ok { status = status, headers = headers, body = text }
          | Err why -> Err "the answer's body: {why}")).

# ---- durable fields (std/livefields) --------------------------------------------
Policy = Type (Always | AtMostEvery Int).
Field model = Type (Field Policy (DF.Field model)).
field policy path = Field policy (DF.field path).
custom policy path enc dec = Field policy (DF.custom path enc dec).
each policy path keyOf order = Field policy (DF.each path keyOf order).
durables fields = L.map (fn f -> case f of Field policy field ->
  (case policy of Always -> 0 | AtMostEvery ms -> ms, field)) fields.

# ---- a config, and an app over it -------------------------------------------------
SessionConfig = Record {
  address : String, port : Int, title : String, store : String, journal : Bool,
  script : String, watch : List String, rebuild : List String, restart : List String
}.
ServeConfig = Record {
  address : String, port : Int, title : String, store : String, journal : Bool,
  script : String, watch : List String, rebuild : List String, restart : List String,
  body : List G.Attr, ready : Int -> Unit
}.
defaults : SessionConfig.
defaults = { address = "127.0.0.1", port = 8080, title = "Live", store = "live.kvlog", journal = True,
             script = "", watch = [], rebuild = [], restart = [] }.
routedDefaults : ServeConfig.
routedDefaults = { address = "127.0.0.1", port = 8080, title = "Live", store = "live.kvlog", journal = True,
                   script = "", watch = [], rebuild = [], restart = [], body = [], ready = fn port -> Unit }.

Reads = Type (NoReads).
projected cfg body ready spec =
  server = { address = cfg.address, port = cfg.port, title = cfg.title, store = cfg.store,
    journal = cfg.journal, script = cfg.script, watch = cfg.watch,
    rebuild = cfg.rebuild, restart = cfg.restart, body = body, ready = ready };
  options NoReads server spec None None None.
routed cfg spec = options NoReads cfg spec (Some spec.route) (Some spec.title) None.
withStatus cfg spec = options NoReads cfg spec (Some spec.route) (Some spec.title) (Some spec.status).
options routes server spec route title status =
  { routes = routes, server = server, flags = Unit, presentation =
    { fields = spec.fields, codec = spec.codec, css = spec.css, cache = spec.cache,
      view = spec.view, same = spec.same, route = route, title = title, status = status } }.

application spec = Core.App (fn _ -> (spec.init, Core.none))
  (fn ev model ->
    (next, cs) = spec.update ev model;
    (next, Core.Batch (L.map Core.Perform cs)))
  (fn model -> Core.SubBatch (L.map Core.Listen (spec.subs model)))
  (fn model sid -> spec.project sid model).

# Only the driver may deliver asynchronous replies on session zero.
reply ev = case ev of Msg 0 value -> value | _ -> error "Live: expected a driver message on session zero".
liveCommand cmd = case cmd of
    Core.Perform effect -> effect
  | Core.Quit -> Quit
  | Core.After ms event -> After ms (reply event)
  | Core.Run work -> Run (fn u -> reply (work u))
  | Core.Latest key rev work -> Latest key rev (fn u -> reply (work u))
  | Core.Cancel key -> Cancel key
  | _ -> error "Live: unflattened command".
liveSub sub = case sub of
    Core.Listen source -> source
  | Core.Every ms event -> Every ms (reply event)
  | _ -> error "Live: unflattened subscription".

# ---- the driver -------------------------------------------------------------------
# What the server keeps between events:
#   model    the app's
#   saved    what each durable field last wrote, and when (std/livefields)
#   pages    the wire protocol each open page speaks, by session
#   tickets  the newest Latest of each key: the answer to an older one is dropped
#   serial   the last ticket given out
#
# What a turn can be about: an event of the app's, a page that connected (with
# the query it sent) or went away, a subscription's tick (every ms, and its
# message by name), a Latest's answer, the end of a durable field's window.
Turn msg = Type (Came (Ev msg) | Arrived Int String | Gone Int | Due Int String
               | Answered String Int msg | Settled String).

driver options = Core.driver (fn application -> runDriver options application).

runDriver options application =
  Core.App ini upd subs project = application;
  (init, initial) = Core.init application options.flags;
  cfg = options.server;
  shown = options.presentation;
  app = { fields = durables shown.fields, codec = shown.codec, css = shown.css, cache = shown.cache,
          view = shown.view, same = shown.same, route = shown.route, title = shown.title, status = shown.status,
          project = fn sid m -> project m sid, store = cfg.store, journal = cfg.journal,
          subs = fn m -> L.map liveSub (Core.flattenSub (subs m)),
          update = fn ev m -> ((next, cs) = Core.step application ev m; (next, L.map liveCommand cs)) };
  _ = (if cfg.watch == [] and cfg.rebuild == [] and cfg.restart == [] then Unit
       else error "live: watch, rebuild and restart are for the compiled server; under Sol, start the script again");
  store = openStore cfg.store;
  model = (case DF.restore app.fields store init of Ok m -> m | Err why -> error "live: restore failed: {why}");
  _ = save cfg.store (DF.begin app.fields store model);
  st0 = { model = model, saved = DF.fresh app.fields init model, pages = M.empty Ord.int,
          tickets = M.empty S.compare, serial = 0 };
  commands = L.map liveCommand initial;
  (st, effects) = (case commands of
      [] -> (st0, [])
    | _ -> finish app (processTurn (seen app) app.update (model, L.map (fn c -> (0, c)) commands)) (st0, []));
  _ = View.liveApp cfg.address cfg.port st (L.reverse effects) (ready cfg) (page cfg app) (heard app)
        (step app) (frame app) (ticks app);
  if stops effects then "quit" else "stopped".

ready cfg port =
  _ = say "live: http://{if cfg.address == "" then "127.0.0.1" else cfg.address}:{port}/  (store {cfg.store})\n";
  _ = print "ready {port}";
  cfg.ready port.
say text = case IO.stderrText text of _ -> Unit.

# what the server was told, as the turn it asks for
heard app kind n text =
  if kind == 0 then Arrived n text
  else if kind == 1 then Came (W.event Msg Refused app.codec app.route n text)
  else if kind == 2 then Gone n
  else Due n text.

# One turn: the state after it, and what it asks of the server, in order. An
# effect is (0, sid, frame, _) to send, (1, ms, _, work) to run `work` later and
# away from the turn, its answer being the next turn, or (2, _, _, _) to stop.
step app what st = case turnOf app what st of (st2, effects) -> (st2, L.reverse effects).
send sid text = (0, sid, text, fn u -> Settled "").
later ms work = (1, ms, "", work).
stop = (2, 0, "", fn u -> Settled "").
stops effects = L.any (fn e -> case e of (kind, _, _, _) -> kind == 2) effects.

# (effects are newest first in here)
turnOf app what st = case what of
    Came ev -> advance app ev (st, [])
  | Arrived sid query -> arrive app sid (Enc.query query) st
  | Gone sid -> advance app (Left sid) ({ st | pages = M.remove sid st.pages }, [])
  | Due ms name -> (case wanted app ms name st of
        Some msg -> advance app (Msg 0 msg) (st, [])
      | None -> (st, []))
  | Answered key ticket msg ->
      if M.get key st.tickets == Some ticket
        then advance app (Msg 0 msg) ({ st | tickets = M.remove key st.tickets }, [])
        else (st, [])
  | Settled key -> persist app { st | saved = DF.settled key st.saved } [].

# A session's arrival is its first events: Joined, then (for an app with routes)
# the address its page was opened at. Its first page is drawn after them, and
# followed by how the page is to mirror its client state.
arrive app sid params st =
  url = W.param "url" params;
  joined = advance app (Joined sid) ({ st | pages = M.insert sid (W.protocolOf (W.param "lv" params)) st.pages }, []);
  (_, asked) = joined;
  there = (case app.route of
      Some f -> if url == "" or stops asked then joined else advance app (Msg sid (f url)) joined
    | None -> joined);
  (st2, effects) = there;
  mirror = L.concatMap (fn s -> case s of SyncClientState ms msg -> [W.syncFrame app.codec ms msg] | _ -> []) (app.subs st2.model);
  (st2, L.append (L.map (send sid) (L.take 1 mirror)) effects).

advance app ev (st, effects) = finish app (turn (seen app) app.update ev st.model) (st, effects).

# after `update` and its replies: what of the model is due on disk, then the
# commands left for the server
finish app result (st, effects) =
  (model, commands, _) = result;
  (st2, effects2) = persist app { st | model = model } effects;
  (st3, effects3) = L.fold (perform app) (st2, effects2) commands;
  # a program that stops leaves nothing unwritten, whatever the windows say
  _ = (if stops effects3 then save app.store (DF.flush app.fields model st3.saved) else Unit);
  (st3, effects3).

persist app st effects =
  (recs, calls, saved) = DF.persist app.fields st.model (Sys.uptimeMs Unit) st.saved;
  _ = save app.store recs;
  ({ st | saved = saved }, L.append (L.map (fn call -> (key, ms) = call; later ms (fn u -> Settled key)) calls) effects).

perform app (st, effects) command = case command of
    After ms msg -> (st, later ms (fn u -> Came (Msg 0 msg)) :: effects)
  | Run work -> (st, later 0 (fn u -> Came (Msg 0 (work Unit))) :: effects)
  | Latest key rev work ->
      ticket = st.serial + 1;
      ({ st | serial = ticket, tickets = M.insert key ticket st.tickets },
       later 0 (fn u -> Answered key ticket (work Unit)) :: effects)
  | Cancel key -> ({ st | tickets = M.remove key st.tickets }, effects)
  | Navigate sid url -> (st, send sid (W.navFrame url) :: effects)
  | Visit sid url ->
      # the page's address first, then the route, as the session's own message
      moved = (case app.route of
          Some f -> L.map (fn s -> later 0 (fn u -> Came (Msg s (f url))))
            (if sid == 0 then M.keys st.pages else if M.member sid st.pages then [sid] else [])
        | None -> []);
      (st, L.revOnto moved (send sid (W.visitFrame url) :: effects))
  | Emit sid name detail -> (st, send sid (W.emitFrame name detail) :: effects)
  | Quit -> (st, stop :: effects)
    # the in-turn commands were performed by `turn`; none reach here
  | _ -> (st, effects).

# ---- subscriptions -----------------------------------------------------------------
# a ticker is told apart by its interval and its message's wire form
nameOf codec msg = J.render (J.fromWire (codec.enc msg)).
ticks app st = L.concatMap (fn s -> case s of
    Every ms msg -> [(ms, nameOf app.codec msg)]
  | _ -> []) (app.subs st.model).
# the message of a tick, while the app still asks for it
wanted app ms name st = L.fold (fn found s -> case found of
    Some _ -> found
  | None -> (case s of
        Every every msg -> if every == ms and nameOf app.codec msg == name then Some msg else None
      | _ -> None)) None (app.subs st.model).

# ---- what a page is shown ------------------------------------------------------------
# The answer to a GET: (status, content type, body). `next` is the number the
# next session will have.
page cfg app next target st =
  at = strIndexOf "?" target;
  path = if at < 0 then target else S.left at target;
  html = fn sid view title status ->
    (((s, d), _) = app.view sid view app.cache;
     (status, "text/html; charset=utf-8", W.document cfg (app.css view) s d title));
  case app.route of
      Some f ->
        # the first paint of an address is what a session that joined there would
        # see: Joined and the route, run on a copy, their commands dropped
        (joined, _) = app.update (Joined next) st.model;
        (there, _) = app.update (Msg next (f (if at == String.len target - 1 then path else target))) joined;
        view = app.project next there;
        html next view (case app.title of Some g -> g view | None -> cfg.title) (case app.status of Some g -> g view | None -> 200)
    | None -> if path == "/" then html 0 (app.project 0 st.model) cfg.title 200
              else (404, "text/plain; charset=utf-8", "no such page\n").

# What takes one page from what it shows to the state: the frames, and what it
# then shows. `before` is [] for a page that shows nothing yet.
frame app sid before st =
  view = app.project sid st.model;
  title = (case app.title of Some g -> g view | None -> "");
  drawn = fn cache -> (((s, d), after) = app.view sid view cache;
    { statics = s, dynamics = d, view = view, title = title, cache = after });
  case before of
      [] -> new = drawn app.cache;
        (W.full new.statics new.dynamics :: (if title == "" then [] else [W.titleFrame title]), new)
    | old :: _ ->
        # nothing this session shows has changed: no render, nothing on the wire
        if app.same view old.view then ([], old) else
          new = drawn old.cache;
          moved = W.change (okOr 0 (O.toResult "no page" (M.get sid st.pages))) old.statics old.dynamics new.statics new.dynamics;
          (L.filter (fn text -> text != "") [moved, if title == old.title then "" else W.titleFrame title], new).

# ---- the wire: std/live's names for what std/livewire holds ------------------------
decodeWire codec wire arg = W.decodeWire codec wire arg.
openWire codec msg = W.openWire codec msg.
firstPaint s d = W.firstPaint s d.
delta old new i acc = W.delta old new i acc.
structural proto s d s2 d2 = W.structural proto s d s2 d2.

# ---- the store: a std/kvlog file, in its text form ----------------------------------
# What a store holds, as std/livefields asks for it. One that is not there is
# made now, so a store that cannot be written is said before anything is served.
openStore path =
  _ = appendNow path "";
  text = readNow path;
  recs = (case records path text of Ok recs -> recs | Err why -> error "live: {why}");
  # a line that a crash cut short must not swallow the next record
  _ = (if text == "" or S.endsWith "\n" text then Unit else appendNow path "\n");
  last = L.fold (fn m rec -> (_, key, v) = rec; M.insert key v m) (M.empty S.compare) recs;
  DF.Store (fn key -> M.get key last) (fn u -> M.keys last).

records path text =
  if Wi.isStream text then Err "{path} is a std/kvlog store in a binary format; Sol reads the text one (Lines)" else
    (recs, bad) = KL.read text;
    _ = (if bad > 0 then say "live: {path}: {bad} unreadable line(s), left as they are\n" else Unit);
    Ok recs.

# records, oldest first, as one write
save path recs = case recs of
    [] -> Unit
  | _ -> now = timeNow Unit;
      appendNow path (strJoin "" (L.map (fn rec -> (key, v) = rec; KL.line now key v) recs)).

# ---- the journal: every event, so the model can be rebuilt from the log alone --------
seen app ev = if app.journal then save app.store [("$event", evJson app.codec ev)] else Unit.
evJson codec ev = case ev of
    Msg sid m -> W.msgRecord codec sid m
  | Joined sid -> W.record "joined" sid []
  | Left sid -> W.record "left" sid []
  | Refused sid why -> W.record "refused" sid [("why", J.Text why)].
evOf codec v = W.replayed Msg Joined Left Refused codec v.

# the model rebuilt from NOTHING but `init`, `update` and the journal in a store
# file: no commands are performed, nothing is written
replay app path = if not (exists path) then Ok app.init else case Try.readPath path of
    Err why -> Err "{path}: {why}"
  | Ok text -> (case records path text of
        Err why -> Err why
      | Ok recs ->
          decode = fn index v -> (case evOf app.codec v of Ok ev -> Ok ev | Err why -> Err "event {index}: {why}");
          Core.replayRecords decode app.update app.init
            (L.concatMap (fn rec -> (_, key, v) = rec; if key == "$event" then [v] else []) recs)).

# ---- one turn, for the driver and for tests (std/live's `turn`) -----------------------
# `seen` the event, `update`, then the in-turn commands in order, each reply
# through `update` at once: (model, the commands left for the server, False).
# (True would be a durable write that failed, which only Append and Put report.)
turn seen update ev model = processTurn seen update (timed seen update ev model).
processTurn seen update first =
  case Core.process 4096 (fn msg old -> timed seen update msg old) inTurn first of
      Ok result -> result
    | Err why -> error "Live.turn: synchronous command limit reached".
# Sol's clock counts milliseconds, so Took answers whole ones, in us
timed seen update ev model =
  _ = seen ev;
  t0 = Sys.uptimeMs Unit;
  (next, commands) = update ev model;
  took = 1000 * (Sys.uptimeMs Unit - t0);
  (next, L.map (fn c -> (took, c)) commands).
inTurn pair = case pair of (took, c) -> (case c of
    WriteFile path text toMsg -> respond (toMsg (replaceFile path text))
  | Now toMsg -> respond (toMsg (timeNow Unit))
  | Took toMsg -> respond (toMsg took)
  | other -> Core.Defer other).
respond msg = Core.Respond [Msg 0 msg] False.

# Written beside and renamed over, so a reader never sees half of it. The file
# is its owner's alone (0600), as every file Sol's writer makes.
replaceFile path text =
  beside = "{path}.tmp-{Sys.uptimeMs Unit}";
  case written beside text of
      Err why -> Err "{path}: {why}"
    | Ok _ -> (case Fs.renameNow beside path True of
          Ok _ -> Ok Unit
        | Err (FsError _ _ _ why) -> Err "{path}: {why}").
written path text = case Utf8.encode text of
    Err why -> Err why
  | Ok bytes -> (case Stream.openWrite path 65536 of
        Err why -> Err why
      | Ok w ->
          (wrote, w2) = Stream.writeChunk bytes w;
          closed = Stream.closeWrite w2;
          (case wrote of Err why -> Err why | Ok _ -> closed)).
