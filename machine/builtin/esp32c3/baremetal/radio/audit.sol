# Check pinned C3 binaries and report imports reachable from BLE and Wi-Fi APIs.
#
#   fpr sol audit.sol SOURCE {ble,wifi} [--prefix PREFIX] [--rom-reference ROM_REFERENCE]
#
# SOURCE is the pinned esp-wifi-sys checkout, --prefix the RV32 GNU tool prefix
# (default riscv32-esp-elf-), --rom-reference the pinned esp-hal checkout for C3
# ROM exports. generate_bt, generate_wifi and check_wifi_layout `use` this file
# for verifyPackage and romScripts.
#
# archives.json is found next to this file: under $FPRISC_ROOT when it is set,
# else in the repository that contains the current directory.
J = use "std/jsondoc".
L = use "std/list".
Ord = use "std/order".
CLI = use "../../../../../sol/lib/cli".
D = use "../../../../../sol/lib/digest".

radioPath = "machine/builtin/esp32c3/baremetal/radio".
package = "esp-wifi-sys-esp32c3".
common = ["libphy.a","libcoexist.a","libprintf.a"].
bleArchives = List.append ["libbtdm_app.a","libbtbb.a"] common.
bleRoots = ["btdm_osi_funcs_register","btdm_controller_init","btdm_controller_enable",
  "btdm_controller_disable","btdm_controller_deinit","API_vhci_host_send_packet",
  "API_vhci_host_check_send_available","API_vhci_host_register_callback"].
wifiArchives = List.append ["libcore.a","libespnow.a","libmesh.a","libnet80211.a","libpp.a",
  "libregulatory.a","libsmartconfig.a","libwapi.a","libwpa_supplicant.a"] common.
wifiRoots = ["esp_wifi_init_internal","esp_wifi_start","esp_wifi_stop","esp_wifi_scan_start",
  "esp_wifi_set_config","esp_wifi_connect_internal","esp_wifi_disconnect_internal","esp_wifi_internal_tx"].

# ---- shared helpers ---------------------------------------------------------------
# the message on stderr, then the exit status
die code message = _ = IO.stderrText "{message}\n"; _ = Script.exit code; error message.
setting name fallback = case unwrap (Env.get name) of
    EnvText value -> if value == "" then fallback else value
  | EnvMissing -> fallback.
sortStrings xs = L.sortWith Ord.string xs.
# a path in Python's pathlib spelling: no empty or "." components, no trailing slash
normPath p =
  parts = List.filter (fn s -> s != "" and s != ".") (String.split 47 p);
  body = String.join "/" parts;
  if String.startsWith "/" p then "/" + body else if body == "" then "." else body.
joinPath a b = normPath "{a}/{b}".
absolute p = if String.startsWith "/" p then normPath p else joinPath (unwrap (IO.cwd Unit)) p.
parentDir p = parts = String.split 47 (normPath p);
  q = String.join "/" (List.take (List.len parts - 1) parts);
  if List.len parts <= 1 then (if String.startsWith "/" p then "/" else ".")
  else if q == "" then "/" else q.

# The repository root: $FPRISC_ROOT, else the nearest ancestor of the current
# directory that holds this radio directory.
findRootFrom : unsafe String -> Result String String .
findRootFrom dir = if exists "{dir}/{radioPath}/archives.json" then Ok dir
  else if dir == "/" or dir == "." then Err "run inside the FP-RISC repository or set FPRISC_ROOT"
  else findRootFrom (parentDir dir).
findRoot : unsafe Unit -> String .
findRoot u = case unwrap (Env.get "FPRISC_ROOT") of
    EnvText path -> if path == "" then unwrap (findRootFrom (unwrap (IO.cwd Unit))) else absolute path
  | EnvMissing -> unwrap (findRootFrom (unwrap (IO.cwd Unit))).
radioDir root = "{root}/{radioPath}".

# ---- text scanning: the regular-expression shapes the generators need -------------
isWord c = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95.
isDigit c = c >= 48 and c <= 57.
isBlank c = c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12.
# the end of the run of characters from i that satisfy p
# (each walk carries fuel from the text's length: every step advances at least one byte)
runGo : (Int -> Bool) -> String -> (fuel : Int | measure fuel) -> Int -> Int .
runGo p s fuel i | fuel <= 0 = i.
runGo p s fuel i = if i < String.len s and p (String.at s i) then runGo p s (fuel - 1) (i + 1) else i.
runEnd p s i = runGo p s (String.len s - i + 1) i.
textAt lit s i = i >= 0 and String.sub s i (String.len lit) == lit.
lineStart s i = i == 0 or String.at s (i - 1) == 10.
afterNonWord s i = i == 0 or not (isWord (String.at s (i - 1))).
anyPlace s i = True.
# Python's re.findall: try m at each place `anchor` occurs and `valid` holds,
# left to right; a match resumes the scan at its end.
scanGo : (String -> Int -> Bool) -> (Int -> Result (a, Int) String) -> String -> String -> (fuel : Int | measure fuel) -> Int -> List a -> List a .
scanGo valid m anchor s fuel from acc | fuel <= 0 = List.rev acc.
scanGo valid m anchor s fuel from acc = i = strIndexFrom anchor s from;
  if i < 0 then List.rev acc
  else if not (valid s i) then scanGo valid m anchor s (fuel - 1) (i + 1) acc
  else case m i of
      Ok (x, stop) -> scanGo valid m anchor s (fuel - 1) (if stop > i then stop else i + 1) (x :: acc)
    | Err e -> scanGo valid m anchor s (fuel - 1) (i + 1) acc.
findAll valid anchor m s = scanGo valid m anchor s (String.len s + 1) 0 [].
# the first match, as re.search
search valid anchor m s = case findFirst valid m anchor s (String.len s + 1) 0 of Ok x -> Ok x | Err e -> Err "no match for {anchor}".
findFirst : (String -> Int -> Bool) -> (Int -> Result (a, Int) String) -> String -> String -> (fuel : Int | measure fuel) -> Int -> Result a String .
findFirst valid m anchor s fuel from | fuel <= 0 = Err "none".
findFirst valid m anchor s fuel from = i = strIndexFrom anchor s from;
  if i < 0 then Err "none"
  else if not (valid s i) then findFirst valid m anchor s (fuel - 1) (i + 1)
  else case m i of Ok (x, stop) -> Ok x | Err e -> findFirst valid m anchor s (fuel - 1) (i + 1).
# the first `lit` at or after i, or -1, walking from i (strIndexFrom re-encodes the
# whole string on every call, which is slow on a large file)
indexGo : String -> String -> (fuel : Int | measure fuel) -> Int -> Int .
indexGo lit s fuel i | fuel <= 0 = 0 - 1.
indexGo lit s fuel i = if i + String.len lit > String.len s then 0 - 1
  else if String.at s i == String.at lit 0 and textAt lit s i then i else indexGo lit s (fuel - 1) (i + 1).
indexFrom lit s i = if lit == "" then i else indexGo lit s (String.len s - i + 1) (if i < 0 then 0 else i).
# the text from i up to the first `stop` (non-greedy .*? with re.S), and the index after `stop`
upTo stop s i = j = indexFrom stop s i; if j < 0 then Err "unterminated" else Ok (String.slice s i j, j + String.len stop).
# the offsets of the lines of s that start with `prefix`
linesStarting prefix s = (offsets, end) = List.fold (fn acc line -> (found, at) = acc;
    (if String.startsWith prefix line then at :: found else found, at + String.len line + 1)) ([], 0) (String.split 10 s);
  List.rev offsets.
# a run of word characters at i (\w+)
wordFrom s i = j = runEnd isWord s i; if j > i then Ok (String.slice s i j, j) else Err "word".
digitsFrom s i = j = runEnd isDigit s i; if j > i then Ok (String.slice s i j, j) else Err "digits".
expectText lit s i = if textAt lit s i then Ok (i + String.len lit) else Err "expected {lit}".
# dict(pairs): the last value of each key, keys in first-seen order
dictOf pairs = keys = List.fold (fn acc kv -> (k, v) = kv; if List.has k acc then acc else List.append acc [k]) [] pairs;
  List.map (fn k -> (k, lookup k pairs)) keys.
lookupLast key pairs = List.fold (fn acc kv -> (k, v) = kv; if k == key then Ok v else acc) (Err "KeyError: '{key}'") pairs.
lookup key pairs = unwrap (lookupLast key pairs).

# hexadecimal: Python's f"{n:x}" for n >= 0, and int(text, 16)
hexDigitOf d = String.sub "0123456789abcdef" d 1.
hexGo : (fuel : Int | measure fuel) -> Int -> String -> String .
hexGo fuel n acc | fuel <= 0 = acc.
hexGo fuel n acc = if n == 0 and acc != "" then acc else hexGo (fuel - 1) (n / 16) (hexDigitOf (n % 16) + acc).
lowerHex n = hexGo 64 n "".
hexValue text = List.fold (fn acc c -> acc * 16 + (if c >= 48 and c <= 57 then c - 48 else if c >= 97 and c <= 102 then c - 87 else if c >= 65 and c <= 70 then c - 55 else 0)) 0 (String.codes text).

# ---- the lock --------------------------------------------------------------------
fileSha256 path = unwrap (D.sha256File path).

# Every locked file's SHA-256 must match; answers the lock document.
verifyPackage radio source =
  lock = unwrap (J.parse (readPath "{radio}/archives.json"));
  entries = unwrap (J.fields (unwrap (J.get "sha256" lock)));
  _ = List.map (fn kv -> (name, expected) = kv;
        if fileSha256 (joinPath source name) != unwrap (J.text expected) then error "SHA-256 mismatch for {name}" else Unit) entries;
  lock.
lockText key lock = unwrap (J.text (unwrap (J.get key lock))).

# ---- ROM linker scripts -----------------------------------------------------------
# text without its /* ... */ comments (an unterminated one stays)
stripGo : (fuel : Int | measure fuel) -> String -> String .
stripGo fuel s | fuel <= 0 = s.
stripGo fuel s = start = String.indexOf "/*" s;
  stop = strIndexFrom "*/" s (start + 2);
  if start < 0 or stop < 0 then s else String.slice s 0 start + stripGo (fuel - 1) (String.slice s (stop + 2) (String.len s)).
stripComments s = stripGo (String.len s + 1) s.
# the names of lines of the form INCLUDE "name"
includeName line = if not (String.startsWith "INCLUDE \"" line) then [] else
  rest = String.slice line 9 (String.len line);
  close = String.indexOf "\"" rest;
  if close <= 0 then [] else [String.slice rest 0 close].

# The ROM scripts named by rom-functions.x at the pinned esp-hal revision,
# without the software fallbacks in rom/additional.ld.
romScripts reference revision =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["git","-C",reference,"rev-parse","HEAD"] "" [] "" 0));
  actual = (if code == 0 then String.trim out else error "git -C {reference} rev-parse HEAD exited {code}: {err}");
  _ = (if actual != revision then error "ROM reference revision mismatch: {actual}" else Unit);
  directory = joinPath reference "esp-rom-sys/ld/esp32c3";
  includes = stripComments (readPath "{directory}/rom-functions.x");
  names = List.concat (List.map includeName (String.lines includes));
  List.map (fn name -> joinPath directory name) (List.filter (fn name -> name != "rom/additional.ld") names).

# ---- the audit ---------------------------------------------------------------------
runChecked argv = status = unwrap (Proc.streamNow (ProcessSpec argv "" [] "" 0));
  if status == 0 then Unit else error "Command {argv} returned non-zero exit status {status}.".
queryChecked argv = ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec argv "" [] "" 0));
  _ = (if err != "" then IO.stderrText err else Ok Unit);
  if code == 0 then out else error "Command {argv} returned non-zero exit status {code}.".
diffList xs ys = List.filter (fn x -> not (List.has x ys)) xs.
dedupSorted xs = List.rev (List.fold (fn acc x -> case acc of y :: rest -> if x == y then acc else x :: acc | [] -> [x]) [] xs).

audit radio source mode prefix romReference =
  lock = verifyPackage radio source;
  rom = (if romReference == "" then []
         else List.concat (List.map (fn s -> ["-T", s]) (romScripts romReference (lockText "esp_radio_reference" lock))));
  (archives, roots) = (if mode == "ble" then (bleArchives, bleRoots) else (wifiArchives, wifiRoots));
  symbols = List.concat (List.map (fn r -> ["-u", r]) roots);
  inputs = List.map (fn lib -> joinPath source "{package}/libs/{lib}") archives;
  work = tempDir "fpr-c3-radio-";
  obj = "{work}/radio.o";
  _ = runChecked (List.concat [["{prefix}ld","-r","--gc-sections","-o",obj], symbols, rom, ["--start-group"], inputs, ["--end-group"]]);
  output = queryChecked ["{prefix}nm","-g","-P",obj];
  entries = List.map String.words (List.filter (fn line -> String.trim line != "") (String.lines output));
  kind e = if List.len e > 1 then e ! 1 else "";
  defined = List.map (fn e -> e ! 0) (List.filter (fn e -> List.has (kind e) ["T","W"]) entries);
  missing = dedupSorted (sortStrings (diffList roots defined));
  _ = (if missing != [] then error "Missing expected API exports: {String.join ", " missing}" else Unit);
  imports = sortStrings (List.map (fn e -> e ! 0) (List.filter (fn e -> List.has (kind e) ["U","v","w"]) entries));
  target = (if rom != [] then " after C3 ROM resolution" else "");
  _ = print "{mode} {lockText "revision" lock}: {List.len imports} external symbols{target}";
  print (String.join "\n" imports).

# ---- command line -------------------------------------------------------------------
usage = "usage: audit.sol [-h] [--prefix PREFIX] [--rom-reference ROM_REFERENCE] source \{ble,wifi}".
help = "{usage}\n\nCheck pinned C3 binaries and report imports reachable from BLE and Wi-Fi APIs.\n\npositional arguments:\n  source                pinned esp-wifi-sys checkout\n  \{ble,wifi}\n\noptions:\n  -h, --help            show this help message and exit\n  --prefix PREFIX       RV32 GNU tool prefix\n  --rom-reference ROM_REFERENCE\n                        pinned esp-hal checkout for C3 ROM exports".
usageError message = die 2 "{usage}\naudit.sol: error: {message}".
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "prefix" "" CLI.One, CLI.Option "rom-reference" "" CLI.One].

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [source, mode] ->
        if mode != "ble" and mode != "wifi" then usageError "argument mode: invalid choice: '{mode}' (choose from ble, wifi)"
        else audit (radioDir (findRoot Unit)) source mode (CLI.valueOr "riscv32-esp-elf-" "prefix" parsed) (CLI.valueOr "" "rom-reference" parsed)
    | [] -> usageError "the following arguments are required: source, mode"
    | [source] -> usageError "the following arguments are required: mode"
    | more -> usageError "unrecognized arguments: {String.join " " (List.drop 2 more)}".

>! entry Unit.
