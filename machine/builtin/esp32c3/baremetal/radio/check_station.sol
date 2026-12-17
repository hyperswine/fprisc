# Provision the C3 station test over USB and verify local IPv4 echo from this Mac.
#
#   fpr sol check_station.sol PORT SSID ADDRESS [--open] [--reconnect]
#
# ADDRESS is an unused private IPv4 address on the isolated test network. The WPA2
# passphrase is read from the C3_TEST_AP_PASSPHRASE environment variable (the Python
# checker prompted for it); --open uses an open test AP instead.
#
# check_ble, check_coex and radio_ota `use` this file for the console (`until`),
# the failure helpers, provisioning and `check`.
CLI = use "../../../../../sol/lib/cli".

# ---- time, text and failure -------------------------------------------------------------
nowUs u = Sys.mtime Unit / 10.
die code message = _ = IO.stderrText "{message}\n"; _ = Script.exit code; error message.
# a fixed-point decimal of value / 10^places, rounded half up (non-negative values)
pow10 n = List.fold (fn a i -> a * 10) 1 (List.range 1 n).
fixed places value = scale = pow10 places; whole = value / scale; frac = str (value % scale);
  if places == 0 then str whole else "{whole}.{String.repeat (places - String.len frac) "0"}{frac}".
# microseconds as seconds with 3 decimals and as milliseconds with 1 decimal
seconds3 us = fixed 3 ((us + 500) / 1000).
millis1 us = fixed 1 ((us + 50) / 100).
bytesOf text = unwrap (Utf8.encode text).
# close the port, then fail
closeFail port message = _ = Serial.close port; error message.
# send Q (stop the test), close the port, then fail: Python's `finally: write(b"Q")`
quitFail port message = (w, p2) = Serial.write (bytesOf "Q") port; _ = Serial.close p2; error message.
sendText text port = (w, p2) = Serial.write (bytesOf text) port;
  case w of Ok u -> p2 | Err e -> closeFail p2 e.
sendBytes bytes port = (w, p2) = Serial.write bytes port;
  case w of Ok u -> p2 | Err e -> closeFail p2 e.
openPort path = case Serial.open path 115200 of Ok p -> p | Err e -> error e.
# Path.resolve(): the real path when it exists, else the absolute spelling
resolvePath path = case Proc.runNow (ProcessSpec ["realpath", path] "" [] "" 0) of
    Ok (ProcessResult 0 out err) -> String.trim out
  | _ -> if String.startsWith "/" path then path else "{unwrap (IO.cwd Unit)}/{path}".
# an argparse type=int option
intOption usageError name fallback parsed = text = CLI.valueOr "" name parsed;
  if text == "" then fallback else case Try.parseInt (String.trim text) of
      Ok n -> n
    | Err e -> usageError "argument --{name}: invalid int value: '{text}'".

# ---- patterns: the regular expressions the firmware lines are matched against ---------
# literal text, (\d+) and (A|B) groups, matched against a whole line
Part = Type (Lit String | Digits | Choice (List String)).
Pattern = Record { text : String, parts : List Part }.
partStep acc c = (parts, buf, group, inGroup) = acc;
  if inGroup then (if c == 41 then
      (List.append parts [if group == "\\d+" then Digits else Choice (String.split 124 group)], "", "", False)
    else (parts, buf, group + String.fromCode c, True))
  else if c == 40 then (if buf == "" then parts else List.append parts [Lit buf], "", "", True)
  else (parts, buf + String.fromCode c, group, False).
pattern text = (parts, buf, group, inGroup) = List.fold partStep ([], "", "", False) (String.codes text);
  { text = text, parts = if buf == "" then parts else List.append parts [Lit buf] }.
shown p = "b'{String.replace "\\" "\\\\" p.text}'".
isDigit c = c >= 48 and c <= 57.
digitEnd s i = List.fold (fn acc j -> if acc == j and j < String.len s and isDigit (String.at s j) then j + 1 else acc) i (List.range i (String.len s)).
matchParts : (parts : List Part | measure parts) -> String -> Int -> Result (List String) String .
matchParts parts s i = case parts of
    [] -> if i == String.len s then Ok [] else Err "trailing text"
  | Lit text :: rest -> if String.sub s i (String.len text) == text then matchParts rest s (i + String.len text) else Err "literal"
  | Digits :: rest -> stop = digitEnd s i;
      List.fold (fn acc e -> case acc of Ok r -> acc | Err x -> mapOk (fn gs -> String.slice s i e :: gs) (matchParts rest s e))
        (Err "digits") (if stop > i then List.rev (List.range (i + 1) stop) else [])
  | Choice alternatives :: rest ->
      List.fold (fn acc alt -> case acc of Ok r -> acc | Err x ->
          if String.sub s i (String.len alt) == alt then mapOk (fn gs -> alt :: gs) (matchParts rest s (i + String.len alt)) else acc)
        (Err "choice") alternatives.
# the groups of a whole-line match
fullMatch p line = matchParts p.parts line 0.
group i groups = groups ! (i - 1).
groupInt i groups = parseInt (group i groups).

connected = pattern "FPR WIFI CONNECTED (\\d+)".
echo = pattern "FPR WIFI ECHO (\\d+)".

# ---- the console ---------------------------------------------------------------------------
# A line without its trailing \r and \n, decoded with replacement.
lineText bytes = text = Utf8.decodeReplace bytes;
  n = List.fold (fn acc j -> if acc == j and j > 0 and (String.at text (j - 1) == 10 or String.at text (j - 1) == 13) then j - 1 else acc)
        (String.len text) (List.rev (List.range 0 (String.len text)));
  String.slice text 0 n.
# Read lines until one matches p, printing each. onLine sees every line first and
# threads its state (check_coex's counters). Answers the groups, or Err: a firmware
# failure, onLine's error, a serial error, or the timeout.
untilGo : unsafe Pattern -> Int -> (s -> String -> Result s String) -> s -> Serial -> (Result (List String) String, s, Serial) .
untilGo p deadline onLine st port =
  remaining = (deadline - nowUs Unit) / 1000;
  if remaining <= 0 then (Err "No C3 response matching {shown p}", st, port) else
  (r, p2) = Serial.expect "\n" remaining port;
  case r of
      Err e -> if String.contains ".expect: timed out" e then untilGo p deadline onLine st p2 else (Err e, st, p2)
    | Ok bytes ->
        line = lineText bytes;
        _ = print line;
        if String.contains "PANIC" line or String.startsWith "C3 trap" line then (Err "C3 reported a firmware failure", st, p2) else
        case onLine st line of
            Err e -> (Err e, st, p2)
          | Ok st2 -> (case fullMatch p line of
                Ok groups -> (Ok groups, st2, p2)
              | Err x -> untilGo p deadline onLine st2 p2).
untilWith : unsafe Pattern -> Int -> (s -> String -> Result s String) -> s -> Serial -> (Result (List String) String, s, Serial) .
untilWith p seconds onLine st port = untilGo p (nowUs Unit + seconds * 1000000) onLine st port.
ignore u line = Ok u.
# what a console failure does: onQuit sends Q first (inside Python's try/finally), onClose only closes
onQuit = True.
onClose = False.
failOn quitting port message = if quitting then quitFail port message else closeFail port message.
# the console without line state
until : unsafe Bool -> Pattern -> Int -> Serial -> (List String, Serial) .
until quitting p seconds port = (r, u, p2) = untilWith p seconds ignore Unit port;
  case r of Ok groups -> (groups, p2) | Err e -> failOn quitting p2 e.

# ---- provisioning ----------------------------------------------------------------------------
# Python's ipaddress.IPv4Address: four strict decimal octets
octet text = codes = String.codes text;
  if text == "" or String.len text > 3 or not (List.all isDigit codes) or (text != "0" and String.startsWith "0" text) then Err text
  else if parseInt text > 255 then Err text else Ok (parseInt text).
ipv4 text = parts = String.split 46 text;
  octets = List.map octet (if String.endsWith "." text then List.append parts [""] else parts);
  if List.len octets != 4 then Err "invalid IPv4Address value: '{text}'"
  else case collect octets of Ok xs -> Ok xs | Err e -> Err "invalid IPv4Address value: '{text}'".
asInt xs = List.fold (fn acc x -> acc * 256 + x) 0 xs.
inNet ip net bits = shift = pow2 (32 - bits); asInt ip / shift == asInt net / shift.
pow2 n = List.fold (fn a i -> a * 2) 1 (List.range 1 n).
privateNets = [([0,0,0,0],8),([10,0,0,0],8),([127,0,0,0],8),([169,254,0,0],16),([172,16,0,0],12),([192,0,0,0],24),
  ([192,0,0,170],31),([192,0,2,0],24),([192,168,0,0],16),([198,18,0,0],15),([198,51,100,0],24),([203,0,113,0],24),
  ([240,0,0,0],4),([255,255,255,255],32)].
privateExceptions = [([192,0,0,9],32),([192,0,0,10],32)].
# is_private as Python 3.13+ defines it
isPrivate ip = List.any (fn n -> (net, bits) = n; inNet ip net bits) privateNets
  and not (List.any (fn n -> (net, bits) = n; inNet ip net bits) privateExceptions).
isLoopback ip = inNet ip [127,0,0,0] 8.
isUnspecified ip = asInt ip == 0.
isMulticast ip = inNet ip [224,0,0,0] 4.
dotted ip = String.join "." (List.map str ip).

# The USB provisioning message: SSID and passphrase lengths, the address, then both.
provisionMessage ip ssid password =
  s = bytesOf ssid;
  w = bytesOf password;
  sl = Bytes.toList s;
  wl = Bytes.toList w;
  if Bytes.len s < 1 or Bytes.len s > 32 or List.has 0 sl then Err "The SSID must have 1–32 bytes with no NUL"
  else if wl != [] and (Bytes.len w < 8 or Bytes.len w > 63 or List.any (fn b -> b < 32 or b > 126) wl) then Err "WPA2 test passphrase must have 8–63 printable ASCII bytes"
  else if not (isPrivate ip) or isLoopback ip or isUnspecified ip or isMulticast ip then Err "Use an unused private IPv4 address on the isolated test network"
  else Ok (Bytes.concat [unwrap (Bytes.fromList (List.append [Bytes.len s, Bytes.len w] ip)), s, w]).
provision ip ssid password = unwrap (provisionMessage ip ssid password).

passphraseVariable = "C3_TEST_AP_PASSPHRASE".
# the test AP passphrase: "" for an open network, else from the environment
passphrase openNetwork = if openNetwork then "" else case unwrap (Env.get passphraseVariable) of
    EnvText value -> if value == "" then error "Set {passphraseVariable} to the test AP passphrase, or pass --open" else value
  | EnvMissing -> error "Set {passphraseVariable} to the test AP passphrase, or pass --open".

# ---- the station check -----------------------------------------------------------------------
ping argv timeoutMs = case Proc.runNow (ProcessSpec argv "" [] "" timeoutMs) of
    Ok (ProcessResult code out err) -> code
  | Err e -> 0 - 1.

checkEcho : unsafe List Int -> Int -> Serial -> Serial .
checkEcho ip generation port =
  (association, p1) = until onQuit connected 120 port;
  if groupInt 1 association != generation then quitFail p1 "Expected association generation {generation}" else
  if ping ["ping", "-c", "3", "-W", "1000", dotted ip] 12000 != 0 then quitFail p1 "The Mac received no IPv4 echo reply" else
  (count, p2) = until onQuit echo 10 p1;
  if groupInt 1 count < 1 then quitFail p2 "The C3 did not count an IPv4 echo reply" else
  _ = print "IPv4 echo verified on association {generation}";
  p2.

afterRestart : unsafe List Int -> Serial -> Serial .
afterRestart ip port =
  _ = print "Restart the test AP and reconnect this Mac to it.";
  (ended, q) = until onQuit (pattern "FPR WIFI LINK ENDED") 120 port;
  checkEcho ip 2 q.

check : unsafe String -> List Int -> String -> Bool -> Bool -> Unit .
check path ip ssid openNetwork reconnect =
  message = provision ip ssid (passphrase openNetwork);
  p0 = sendText "?" (openPort path);
  (a, p1) = until onClose (pattern "FPR C3 FLASH wifi-sta") 15 p0;
  (b, p2) = until onClose (pattern "FPR WIFI CONFIG") 15 p1;
  p3 = sendBytes message p2;
  p4 = checkEcho ip 1 p3;
  p5 = (if reconnect then afterRestart ip p4 else p4);
  p6 = sendText "Q" p5;
  (done, p7) = until onClose (pattern "FPR DONE") 15 p6;
  Serial.close p7.

# ---- command line -------------------------------------------------------------------------------
usage = "usage: check_station.sol [-h] [--open] [--reconnect] port ssid address".
help = "{usage}\n\nProvision the C3 station test over USB and verify local IPv4 echo from this Mac.\nThe WPA2 passphrase comes from ${passphraseVariable}.\n\npositional arguments:\n  port\n  ssid\n  address\n\noptions:\n  -h, --help   show this help message and exit\n  --open       use an open test AP\n  --reconnect  also check after a test AP restart".
usageError message = die 2 "{usage}\ncheck_station.sol: error: {message}".
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "open" "" CLI.Switch, CLI.Option "reconnect" "" CLI.Switch].

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [path, ssid, address] -> (case ipv4 address of
          Err e -> usageError "argument address: {e}"
        | Ok ip -> check path ip ssid (CLI.flag "open" parsed) (CLI.flag "reconnect" parsed))
    | [] -> usageError "the following arguments are required: port, ssid, address"
    | [a] -> usageError "the following arguments are required: ssid, address"
    | [a, b] -> usageError "the following arguments are required: address"
    | more -> usageError "unrecognized arguments: {String.join " " (List.drop 3 more)}".

>! entry Unit.
