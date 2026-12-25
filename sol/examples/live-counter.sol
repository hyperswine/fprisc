# A std/ui page served by a Sol script: std/live's app shape, from
# sol/lib/live.sol. examples/room.fpr is the same thing as a portable program,
# with sessions, commands and a durable field.
#   ./fpr sol sol/examples/live-counter.sol [PORT] [STORE]      then open http://localhost:PORT
Live = use "std/live".
Mvu = use "std/mvu".
UI = use "std/ui".
G = use "std/view".
LJ = use "std/livejs".

Msg = Type (Bump Int | Reset).
codec = @Msg.

# an event that is not a message of a page's (one arrived, left, or sent
# something the codec refused) changes nothing here
update ev m = case ev of
    Live.Msg _ (Bump n) -> ({ m | count = m.count + n }, [])
  | Live.Msg _ Reset -> ({ m | count = 0 }, [])
  | _ -> (m, []).

page m = UI.page UI.day { UI.stack | gap = 4, pad = 4 } [
  UI.label { UI.txt | size = UI.Title } "Count {m.count}",
  UI.hstack { UI.stack | gap = 2 } [
    UI.button UI.btn [G.send codec (Bump 1)] "+1",
    UI.button UI.btn [G.send codec (Bump 10)] "+10",
    UI.button { UI.btn | kind = UI.Quiet } [G.send codec Reset] "reset" ] ].

spec = { init = { count = 0 }, codec = codec, update = update, subs = fn m -> [], fields = [],
         project = fn sid m -> m, same = fn a b -> a == b,
         view = fn sid m cache -> (G.renderStyled (page m), cache), css = fn m -> "", cache = Unit }.

argAt i fallback = case List.drop i (args Unit) of a :: _ -> a | [] -> fallback.
config u = { Live.defaults | port = parseInt (argAt 0 "8080"), store = argAt 1 "counter.kvlog", title = "Counter",
             script = LJ.src Unit }.

>! print (Mvu.run (Live.driver (Live.projected (config Unit) UI.body (fn port -> Unit) spec)) (Live.application spec)).
