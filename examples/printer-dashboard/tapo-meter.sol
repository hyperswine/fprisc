# tapo-meter.sol -- one pass over the printers' energy plugs, for the dashboard.
#
# Intent: the printer host (powerusage.fpr) estimates power unless it finds a
# measurement. This script is what measures: run once a minute by a timer, it
# reads each configured Tapo P110 and writes what it measured to the file the
# host reads. It is a separate process on purpose: the plug's login is a few
# seconds of arithmetic, and a plug that does not answer must never hold up
# the host.
#
#   fpr sol examples/printer-dashboard/tapo-meter.sol CONFIG OUT
#
# CONFIG (kept outside the repository: it names the home network):
#
#   {"subnet": "192.0.2", "password_file": "~/.config/tapo.env", "rescan_s": 900,
#    "meters": [{"id": "x2d", "name": "X2D Printer"}]}
#
# `id` is the printer's id in the host's configuration; `name` is the plug's
# name in the Tapo app. A plug is found by that name, not by an address: the
# router may move it. The address it was last found at is remembered in
# CONFIG.found.json; when that address stops answering, or answers as another
# device, every address of `subnet` (.1 to .254) is asked who it is. A full
# scan can take two minutes, so it is tried again only `rescan_s` seconds after
# the last one (default 900) while a plug stays lost.
#
# OUT, which the host reads (STORE.meters.json beside its store):
#
#   {"schema": 1, "meters": [
#     {"id": "x2d", "at": 1798787999, "watts": 93, "today_wh": 73, "month_wh": 73}]}
#
# `at` is the Unix time of the reading. A plug that could not be read keeps
# its last entry, so the host can see how old the reading is. `month_wh` is
# the plug's counter for the calendar month; the host adds up its differences.
#
# The exit status is 0 when every plug was read, 1 when one was not, 2 for a
# missing argument, configuration or password.
T = use "tapo".
J = use "std/jsondoc".
S = use "std/string".

textOr : String -> String -> J.Json -> String .
textOr fallback key doc = case J.get key doc |>? J.text of Ok v -> v | Err e -> fallback.

numOr : Int -> String -> J.Json -> Int .
numOr fallback key doc = case J.get key doc |>? J.num of Ok v -> v | Err e -> fallback.

itemsOf : String -> J.Json -> List J.Json .
itemsOf key doc = case J.get key doc |>? J.items of Ok xs -> xs | Err e -> [].

docOf : String -> J.Json .
docOf text = case J.parse text of Ok doc -> doc | Err e -> J.JObj [].

home : Unit -> String .
home u = case Env.get "HOME" of Ok (EnvText h) -> h | _ -> "".

expand : String -> String .
expand path = if S.startsWith "~/" path then "{home Unit}{S.dropLeft 1 path}" else path.

nowSeconds : Unit -> Int .
nowSeconds u = case Proc.query (ProcessSpec ["/bin/date", "+%s"] "" [] "" 5000) of
    Ok result -> (case result of ProcessResult status out err -> (case Try.parseInt (S.trim out) of Ok n -> n | Err e -> 0))
  | Err e -> 0.

# The entry of `name` in the found file: (address, when the subnet was last scanned for it).
foundFor : String -> J.Json -> (String, Int) .
foundFor name found = List.fold (fn acc entry ->
    if textOr "" "name" entry == name then (textOr "" "address" entry, numOr 0 "scanned" entry) else acc)
  ("", 0) (itemsOf "found" found).

# The plug at `host`, if it answers and is the one called `name`.
named : String -> String -> String -> Result T.Reading String .
named name password host = T.readPlug host password |>? (fn reading ->
  if reading.name == name then Ok reading else Err "the device there is called \"{reading.name}\"").

# Ask every address of the subnet; the first that is the plug wins.
scan : String -> String -> String -> (String, Result T.Reading String) .
scan subnet name password = List.fold (fn acc last ->
    (address, result) = acc;
    host = "{subnet}.{last}";
    case result of
        Ok reading -> acc
      | Err why -> (if T.answers host 400
          then (case named name password host of Ok reading -> (host, Ok reading) | Err other -> acc)
          else acc))
  ("", Err "no device called \"{name}\" answers on {subnet}.1 to .254") (List.range 1 254).

# One plug: (address to remember, when last scanned, the reading).
passFor : Int -> String -> Int -> String -> J.Json -> J.Json -> (String, Int, Result T.Reading String) .
passFor now subnet rescan password found meter =
  name = textOr "" "name" meter;
  (address, scanned) = foundFor name found;
  first = if address == "" then Err "no address is remembered" else named name password address;
  case first of
      Ok reading -> (address, scanned, first)
    | Err why -> (if subnet == "" then (address, scanned, Err "{why}, and the configuration names no subnet to search")
        else if now - scanned < rescan then (address, scanned, Err "{why}; the next search is in {rescan - (now - scanned)} s")
        else ((at, result) = scan subnet name password;
              ((if at == "" then address else at), now, result))).

entryOf : String -> Int -> T.Reading -> J.Json .
entryOf id now r = J.JObj [("id", J.JStr id), ("at", J.JNum now), ("watts", J.JNum r.watts),
                           ("today_wh", J.JNum r.todayWh), ("month_wh", J.JNum r.monthWh)].

previousOf : String -> J.Json -> List J.Json .
previousOf id previous = List.filter (fn entry -> textOr "" "id" entry == id) (itemsOf "meters" previous).

inputs =
  > (configPath, outPath) = case args Unit of [c, o] -> (c, o) | _ -> ("", "");
    config = docOf (readPathOr "" configPath);
    (config,
     T.passwordIn (readPathOr "" (expand (textOr "~/.config/tapo.env" "password_file" config))),
     docOf (readPathOr "" "{configPath}.found.json"),
     docOf (readPathOr "" outPath)).

outcome =
  >! (config, password, found, previous) = inputs;
     meters = itemsOf "meters" config;
     now = nowSeconds Unit;
     if List.len (args Unit) != 2 then (print "usage: tapo-meter.sol CONFIG OUT" >> (2, "", ""))
     else if List.len meters == 0 then (print "tapo-meter: the configuration lists no meters" >> (2, "", ""))
     else if password == "" then (print "tapo-meter: no TAPO_PASSWORD line in the password file" >> (2, "", ""))
     else if now == 0 then (print "tapo-meter: the clock could not be read" >> (2, "", ""))
     else (
       passes = List.map (fn meter -> (meter, passFor now (textOr "" "subnet" config) (numOr 900 "rescan_s" config) password found meter)) meters;
       entries = List.map (fn pass ->
           (meter, (address, scanned, result)) = pass;
           id = textOr "" "id" meter;
           case result of
               Ok reading -> (print "{id}: {reading.watts} W, {reading.monthWh} Wh this month" >> [entryOf id now reading])
             | Err why -> (print "{id}: not read: {why}" >> previousOf id previous)) passes;
       failed = List.len (List.filter (fn pass -> (meter, (address, scanned, result)) = pass; case result of Ok r -> False | Err e -> True) passes);
       (if failed == 0 then 0 else 1,
        J.render (J.JObj [("schema", J.JNum 1), ("meters", J.JArr (List.fold (fn all some -> List.fold (fn acc e -> e :: acc) all some) [] entries))]) + "\n",
        J.render (J.JObj [("schema", J.JNum 1), ("found", J.JArr (List.map (fn pass ->
            (meter, (address, scanned, result)) = pass;
            J.JObj [("name", J.JStr (textOr "" "name" meter)), ("address", J.JStr address), ("scanned", J.JNum scanned)]) passes))]) + "\n")).

> (code, out, foundText) = outcome;
  if out == "" then Unit else (case args Unit of
      [configPath, outPath] -> (writePath outPath out >> writePath "{configPath}.found.json" foundText)
    | _ -> Unit).

>! (code, out, foundText) = outcome; Script.exit code.
