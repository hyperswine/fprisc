# sol/lib/apihttp.sol -- a std/apiclient `Client` over Sol's own HTTP client.
#
# Intent: std/apihttp for a program Sol runs (sol-vm/Sol/Mod.hs, `standIns`): the
# same names, argument orders and answers. sol/lib/http's limits hold: 30 s
# and 1 MiB of answer. A request is made at once, so call it from an immediate
# statement (`>!`).
C = use "std/apiclient".
Ht = use "http".

client url keyFile =
  if keyFile == "" then Ok (over url "")
  else (case Try.readPath keyFile of
      Err why -> Err "{keyFile}: {why}"
    | Ok text -> (case C.seedOf text of
        Err why -> Err "{keyFile}: {why}"
      | Ok seed -> Ok (over url seed))).

# Sol's clock of the day has seconds; the milliseconds come from the other one,
# and only have to differ from one request to the next
over url seed = { url = url, seed = seed, once = "",
  now = fn u -> timeNow Unit * 1000000 + Sys.uptimeMs Unit % 1000 * 1000, send = send }.

send q = case Utf8.encode q.body of
    Err why -> Err why
  | Ok body -> (case Http.request Ht.defaultOptions (HttpRequest q.method q.url q.headers body) of
        Err (HttpError _ _ why) -> Err why
      | Ok (HttpResponse status headers bytes) -> (case Utf8.decode bytes of
            Err why -> Err "an answer that is not UTF-8: {why}"
          | Ok text -> Ok { status = status, headers = headers, body = text })).
