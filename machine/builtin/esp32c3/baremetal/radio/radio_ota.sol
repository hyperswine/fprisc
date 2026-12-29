# Run C3 radio tests in a temporary OTA slot and restore its original bytes.
#
#   fpr sol radio_ota.sol PORT {ble,wifi,wifi-sta,coex} IMAGE --mac MAC --reference FULL_BACKUP
#       [--observer OBSERVER] [--restarts N] [--ssid SSID] [--address IPV4] [--open]
#       [--reconnect] [--seconds S] [--ble-seconds S]
#   fpr sol radio_ota.sol scan PORT [SSID]
#
# The first form checks the board identity and the supplied 4 MiB backup, selects
# slot 0, stages IMAGE in slot 1 (../../ota_slot.sol), runs the profile's checker,
# then restores the original slot bytes and OTA selection and verifies the journal.
# The checker runs as a child process so that its failure still restores the flash.
# The second form is the passive Wi-Fi scan check alone (the wifi profile's checker).
#
# Tools: ESPTOOL (default esptool.py, esptool 4.x) for the
# device, an ESP-IDF checkout's (IDF_PATH) components/partition_table/gen_esp32part.py (run with python3)
# for the expected partition table, and SOL (default: FPRISC_ROOT's fpr sol) for
# ota_slot.sol and the checkers. Station and coex read the passphrase from
# C3_TEST_AP_PASSPHRASE unless --open (check_station.sol).
CLI = use "../../../../../sol/lib/cli".
A = use "audit".
S = use "check_station".

flashBytes = 4194304.
table = 32768.
ota = 57344.
app0 = 65536.
app1 = 1376256.
journal = 2621440.
journalEnd = 2686976.
sector = 4096.
erased = 4294967295.
hex n = A.lowerHex n.

# ---- bytes ------------------------------------------------------------------------------------
slice from to bytes = case Bytes.slice from (to - from) bytes of Ok b -> b | Err e -> Bytes.empty Unit.
u8 at bytes = case Bytes.u8 at bytes of Some v -> v | None -> 0 - 1.
u16 at bytes = case Bytes.u16le at bytes of Some v -> v | None -> 0 - 1.
u32 at bytes = case Bytes.u32le at bytes of Some v -> v | None -> 0 - 1.
sameBytes a b = Bytes.len a == Bytes.len b and Bytes.toList a == Bytes.toList b.
allErased bytes = List.all (fn b -> b == 255) (Bytes.toList bytes).
# zlib.crc32(data, start): the reflected IEEE CRC-32 continued from `start`
crcByte c b = List.fold (fn r i -> if band r 1 == 1 then bxor (r / 2) 3988292384 else r / 2) (bxor c b) (List.range 1 8).
crc32From start bytes = bxor (List.fold crcByte (bxor start erased) (Bytes.toList bytes)) erased.

# ---- the ESP32-C3 application image (esptool's ESP32C3FirmwareImage) ---------------------------
isFlashAddr addr = (1107296256 <= addr and addr < 1115684864) or (1006632960 <= addr and addr < 1015021568).
Segment = Record { addr : Int, start : Int, size : Int }.
segmentsGo : (n : Int | measure n) -> Bytes -> Int -> List Segment -> Result (List Segment, Int) String .
segmentsGo n data at acc | n <= 0 = Ok (List.rev acc, at).
segmentsGo n data at acc =
  addr = u32 at data; size = u32 (at + 4) data;
  if addr < 0 or size < 0 then Err "unpack requires a buffer of 8 bytes"
  else if at + 8 + size > Bytes.len data then Err "End of file reading segment 0x{hex addr}, length {size} (actual length {Bytes.len data - at - 8})"
  else segmentsGo (n - 1) data (at + 8 + size) ({ addr = addr, start = at + 8, size = size } :: acc).
xorAll bytes = List.fold (fn c b -> bxor c b) 0 (Bytes.toList bytes).
# The checksummed length (with the 32-byte digest) of an intact C3 flash application.
imageSize data revision =
  magic = u8 0 data;
  count = u8 1 data;
  chipId = u16 12 data;
  minRevFull = u16 15 data;
  maxRevFull = u16 17 data;
  digestFlag = u8 23 data;
  bad = Err "Expected an intact ESP32-C3 flash application with an IDF app descriptor";
  if Bytes.len data < 24 then Err "unpack requires a buffer of 16 bytes"
  else if magic != 233 then Err "Invalid firmware image magic=0x{hex magic}"
  else if digestFlag != 0 and digestFlag != 1 then Err "Invalid value for append_digest field (0x{hex digestFlag}). Should be 0 or 1."
  else case segmentsGo count data 24 [] of
      Err e -> Err e
    | Ok (segments, after) ->
        if List.len segments > 16 then Err "Invalid segment count {List.len segments} (max 16). Usually this indicates a linker script problem." else
        checksumAt = after + 15 - after % 16;
        stored = u8 checksumAt data;
        end = checksumAt + 1;
        calc = List.fold (fn c s -> bxor c (xorAll (slice s.start (s.start + s.size) data))) 239 segments;
        digestOk = sameBytes (slice end (end + 32) data) (Sha256.bytes (slice 0 end data));
        first = (case segments of s :: rest -> Ok s | [] -> Err "none");
        appDesc = (case first of Ok s -> isFlashAddr s.addr and sameBytes (slice s.start (s.start + 4) data) (unwrap (Hex.decode "3254cdab")) | Err e -> False);
        if stored < 0 then Err "ord() expected a character, but string of length 0 found"
        else if chipId != 5 or digestFlag != 1 or not digestOk or stored != calc or not appDesc then bad
        else if revision < minRevFull or (maxRevFull != 0 and revision > maxRevFull) then Err "Image chip revision constraints exclude this C3"
        else Ok (end + 32).

# ---- the OTA selector (IDF esp_ota_select_entry_t) ---------------------------------------------
# (selected slot, sequence, sector index or -1)
copyOf metadata index = base = index * sector;
  seq = u32 base metadata; state = u32 (base + 24) metadata; crc = u32 (base + 28) metadata;
  if seq == 0 or seq == erased or crc != crc32From erased (Bytes.putU32le seq) then Ok []
  else if state == 3 or state == 4 then Ok []
  else if state != 2 and state != erased then Err "OTA verification is pending or the selection state is unknown"
  else Ok [(seq, index)].
selection metadata = case collect [copyOf metadata 0, copyOf metadata 1] of
    Err e -> Err e
  | Ok found -> (case List.concat found of
      [] -> if sameBytes metadata (unwrap (Bytes.fromList (List.map (fn i -> 255) (List.range 1 (2 * sector))))) then Ok (0, 0, 0 - 1)
            else Err "No valid OTA selector in the existing metadata"
    | copies -> (seq, index) = List.fold (fn best c -> (bs, bi) = best; (cs, ci) = c;
          if cs > bs or (cs == bs and ci > bi) then c else best) (copies ! 0) copies;
        Ok ((seq - 1) % 2, seq, index)).

# ---- tools ---------------------------------------------------------------------------------------
esptool port after command = List.concat [[A.setting "ESPTOOL" "esptool.py", "--chip", "esp32c3", "--port", port, "--baud", "115200",
  "--before", "default_reset", "--after", after], command].
# run, show the output, answer (status, output)
captured argv = case Proc.runNow (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult code out err) -> _ = IO.stdoutText out; _ = IO.stderrText err; (code, out + err)
  | Err e -> (0 - 1, e).
streamed argv = unwrap (Proc.streamNow (ProcessSpec argv "" [] "" 0)).
mustRun argv = status = streamed argv; if status == 0 then Unit else error "{String.join " " argv} exited {status}".
solCommand root = case unwrap (Env.get "SOL") of
    EnvText path -> if path == "" then ["{root}/fpr", "sol"] else [path]
  | EnvMissing -> ["{root}/fpr", "sol"].
# the expected partition table binary for partitions-journal.csv (IDF's gen_esp32part)
partitionTable root work =
  idf = (case unwrap (Env.get "IDF_PATH") of EnvText p -> p | EnvMissing -> "");
  _ = (if idf == "" then error "Set IDF_PATH (ESP-IDF's export.sh) for the partition table parser" else Unit);
  out = "{work}/partitions-journal.bin";
  _ = mustRun ["python3", "{idf}/components/partition_table/gen_esp32part.py", "--quiet",
               "{root}/machine/builtin/esp32c3/partitions-journal.csv", out];
  unwrap (readBytes out).
saveBytes path bytes = case Stream.openWrite path (if Bytes.len bytes > 0 then Bytes.len bytes else 1) of
    Err e -> error e
  | Ok w -> (r, w2) = Stream.writeChunk bytes w; _ = unwrap r; unwrap (Stream.closeWrite w2).

# the board identity: chip, MAC, no flash encryption or secure boot; answers the chip revision
revisionOf output = marker = "(revision v";
  at = String.indexOf marker output;
  if at < 0 then 0 - 1 else
  rest = String.slice output (at + String.len marker) (String.len output);
  close = String.indexOf ")" rest;
  parts = String.split 46 (String.slice rest 0 (if close < 0 then 0 else close));
  if List.len parts != 2 then 0 - 1 else
  case collect [Try.parseInt (parts ! 0), Try.parseInt (parts ! 1)] of Ok [major, minor] -> major * 100 + minor | _ -> 0 - 1.
macOf output = lines = List.filter (fn l -> String.startsWith "MAC: " l) (String.lines output);
  case lines of l :: rest -> String.lower (String.replace ":" "" (String.trim (String.slice l 5 (String.len l)))) | [] -> "".
identity port mac =
  (s1, macOut) = captured (esptool port "no_reset" ["read_mac"]);
  (s2, security) = captured (esptool port "no_reset" ["get_security_info"]);
  revision = revisionOf macOut;
  if s1 != 0 or s2 != 0 or not (String.contains "Chip is ESP32-C3" macOut) or macOf macOut != mac or revision < 0
     or not (String.contains "Flash Encryption: Disabled" security) or not (String.contains "Secure Boot: Disabled" security)
  then error "Unexpected device, encryption, or secure boot" else revision.

# Device-side digests of (start, bytes) regions in one esptool run; answers the
# starts whose flash differs.
verifyLines lines = (failed, current) = List.fold (fn acc line -> (bad, at) = acc;
    if String.startsWith "Verifying " line then (bad, verifyAddress line)
    else if String.startsWith "-- verify FAILED" line then (List.append bad [at], at) else acc) ([], 0 - 1) lines;
  failed.
verifyAddress line = at = String.indexOf " @ 0x" line;
  if at < 0 then 0 - 1 else A.hexValue (String.slice line (at + 5) (at + 13)).
verifyRegions port after regions =
  work = tempDir "fpr-c3-verify-";
  pairs = List.map (fn r -> (start, bytes) = r; path = "{work}/verify-{hex start}.bin"; _ = saveBytes path bytes; ["0x{hex start}", path]) regions;
  (status, output) = captured (esptool port after (List.append ["verify_flash"] (List.concat pairs)));
  failed = verifyLines (String.lines output);
  if status != 0 and failed == [] then error "esptool verify_flash failed (exit {status})" else failed.
# the first region, in the given order, whose flash differs
firstFailed order failed = List.filter (fn s -> List.has s failed) order.
requireVerified order failed = case firstFailed order failed of
    [] -> Unit
  | start :: rest -> error "C3 flash digest differs at 0x{hex start}".
protectedRegions baseline = [(0, slice 0 ota baseline), (app0, slice app0 app1 baseline), (journalEnd, slice journalEnd flashBytes baseline)].
program port start bytes = path = "{tempDir "fpr-c3-program-"}/program-{hex start}.bin"; _ = saveBytes path bytes;
  mustRun (esptool port "no_reset" ["write_flash", "0x{hex start}", path]).

# ---- the run ------------------------------------------------------------------------------------
Run = Record { port : String, profile : String, image : String, mac : String, reference : String, observer : String,
        restarts : Int, ssid : String, address : String, openNetwork : Bool, reconnect : Bool, seconds : Int, bleSeconds : Int }.

checkLayout o baseline revision image expected work =
  _ = (if Bytes.len baseline != flashBytes or not (sameBytes (slice table (table + Bytes.len expected) baseline) expected)
       then error "Expected the original 4 MiB flash backup with the journal layout" else Unit);
  _ = (if Bytes.len image == 0 or Bytes.len image > journal - app1 or unwrap (imageSize image revision) != Bytes.len image
       then error "Temporary image does not fit the verified C3 slot" else Unit);
  _ = unwrap (imageSize (slice app0 app1 baseline) revision
    |>? (fn _ -> imageSize (slice app1 journal baseline) revision));
  regions = List.append (protectedRegions baseline) [(app1, slice app1 journal baseline), (ota, slice ota app0 baseline)];
  requireVerified [0, app0, journalEnd, app1, ota] (verifyRegions o.port "no_reset" regions);
  (active, seq, index) = unwrap (selection (slice ota app0 baseline));
  if active != 1 then error "Expected the backup to select slot 1" else Unit.

otaSlot root o command = List.concat [solCommand root, ["{root}/machine/builtin/esp32c3/ota_slot.sol", o.port, "--reference", o.reference], command].
stage root o backup =
  status = streamed (otaSlot root o ["select", "0"]);
  if status != 0 then status else streamed (otaSlot root o ["install", "1", o.image, "--replace-backup", backup]).
flagIf on flag = if on then [flag] else [].
checker root o =
  sol = solCommand root;
  radio = A.radioDir root;
  if o.profile == "ble" then List.concat [sol, ["{radio}/check_ble.sol", o.port, o.observer, "--restarts", str o.restarts, "--seconds", str o.bleSeconds]]
  else if o.profile == "wifi" then List.concat [sol, ["{radio}/radio_ota.sol", "scan", o.port, o.ssid]]
  else if o.profile == "wifi-sta" then List.concat [sol, ["{radio}/check_station.sol", o.port, o.ssid, o.address], flagIf o.openNetwork "--open", flagIf o.reconnect "--reconnect"]
  else List.concat [sol, ["{radio}/check_coex.sol", o.port, o.ssid, o.address, o.observer], flagIf o.openNetwork "--open", flagIf o.reconnect "--reconnect", ["--seconds", str o.seconds]].

restore root o baseline length work journalFile =
  revision = identity o.port o.mac;
  failed = verifyRegions o.port "no_reset" (List.append (protectedRegions baseline) [(journal, unwrap (readBytes journalFile))]);
  requireVerified [0, app0, journalEnd] failed;
  _ = (if List.has journal failed then IO.stderrText "Journal changed during the radio test\n" else Ok Unit);
  _ = (if streamed (otaSlot root o ["select", "0"]) != 0 then error "Could not select the original slot 0" else Unit);
  last = app1 + (length + sector - 1) / sector * sector;
  program o.port app1 (slice app1 last baseline);
  requireVerified [app1] (verifyRegions o.port "no_reset" [(app1, slice app1 journal baseline)]);
  # Restore the sector that booted the original slot 1 first. The preceding
  # selector still points at the verified slot 0 until then.
  (active, seq, index) = unwrap (selection (slice ota app0 baseline));
  _ = List.map (fn s -> start = ota + s * sector; program o.port start (slice start (start + sector) baseline)) [index, 1 - index];
  final = verifyRegions o.port "hard_reset" (List.concat [[(ota, slice ota app0 baseline)], protectedRegions baseline, [(journal, unwrap (readBytes journalFile))]]);
  requireVerified [ota, 0, app0, journalEnd] final;
  if List.has journal final then error "Radio test changed the journal. Its live bytes were preserved."
  else print "Restored original firmware and OTA selection. Journal digest matches.".

runOta : unsafe Run -> Unit .
runOta o =
  root = A.findRoot Unit;
  baseline = unwrap (readBytes o.reference);
  image = unwrap (readBytes o.image);
  # ESP image header and first segment header occupy 32 bytes. The
  # application descriptor's 32-byte project name begins 48 bytes later.
  name = slice 80 112 image;
  nul = List.fold (fn acc b -> (i, found) = acc; if found >= 0 then acc else if b == 0 then (i + 1, i) else (i + 1, found)) (0, 0 - 1) (Bytes.toList name);
  project = (case nul of (n, cut) -> if cut < 0 then name else slice 0 cut name);
  _ = (if not (sameBytes project (S.bytesOf "fprisc-c3-{o.profile}")) then error "Image project name does not match the radio test profile" else Unit);
  work = tempDir "fpr-c3-ota-";
  backup = "{work}/slot1.bin";
  saveBytes backup (slice app1 journal baseline);
  expected = partitionTable root work;
  revision = identity o.port o.mac;
  checkLayout o baseline revision image expected work;
  journalFile = "{work}/journal.bin";
  mustRun (esptool o.port "no_reset" ["read_flash", "0x{hex journal}", "0x{hex (journalEnd - journal)}", journalFile]);
  # from here on the original firmware is restored whatever happens
  staged = stage root o backup;
  checked = (if staged == 0 then streamed (checker root o) else 0 - 1);
  restore root o baseline (Bytes.len image) work journalFile;
  if staged != 0 then S.die 1 "Staging the radio image failed (exit {staged}); the original firmware was restored."
  else if checked != 0 then S.die 1 "The {o.profile} check failed (exit {checked}); the original firmware was restored."
  else Unit.

# ---- the passive scan check ------------------------------------------------------------------------
checkScan : unsafe String -> String -> Unit .
checkScan path ssid =
  bytes = S.bytesOf ssid;
  p0 = S.sendText "?" (S.openPort path);
  (a, p1) = S.until S.onClose (S.pattern "FPR C3 FLASH wifi") 15 p0;
  (b, p2) = S.until S.onClose (S.pattern "FPR WIFI SCAN READY") 15 p1;
  p3 = S.sendBytes (Bytes.concat [Bytes.putU8 (Bytes.len bytes), bytes]) p2;
  (seen, p4) = (if ssid == "" then (True, p3) else targetSeen p3);
  (count, p5) = S.until S.onClose (S.pattern "FPR WIFI SCAN APs=(\\d+)") 25 p4;
  (done, p6) = S.until S.onClose (S.pattern "FPR DONE") 15 p5;
  Serial.close p6;
  if S.groupInt 1 count == 0 then error "Wi-Fi scan completed without seeing an access point"
  else if not seen then error "The passive scan missed the requested test AP"
  else print "Wi-Fi passive scan PASS: {S.groupInt 1 count} APs and clean shutdown".
targetSeen : unsafe Serial -> (Bool, Serial) .
targetSeen port = (g, p2) = S.until S.onClose (S.pattern "FPR WIFI TARGET (SEEN|ABSENT)") 25 port; (S.group 1 g == "SEEN", p2).

# ---- command line ------------------------------------------------------------------------------------
usage = "usage: radio_ota.sol [-h] --mac MAC --reference REFERENCE [--observer OBSERVER] [--restarts RESTARTS] [--ssid SSID] [--address ADDRESS] [--open] [--reconnect] [--seconds SECONDS] [--ble-seconds BLE_SECONDS] port \{ble,wifi,wifi-sta,coex} image\n       radio_ota.sol scan port [ssid]".
help = "{usage}\n\nRun C3 radio tests in a temporary OTA slot and restore its original bytes.\n\npositional arguments:\n  port\n  \{ble,wifi,wifi-sta,coex}\n  image\n\noptions:\n  -h, --help            show this help message and exit\n  --mac MAC             12 hex digits for the C3 being tested\n  --reference REFERENCE\n                        verified full-flash backup\n  --observer OBSERVER   compiled CoreBluetooth observer for BLE and coex\n  --restarts RESTARTS\n  --ssid SSID           visible AP for scan, or test AP for station/coex\n  --address ADDRESS     unused station address on the test subnet\n  --open                use an open test AP\n  --reconnect           also verify recovery after an AP restart\n  --seconds SECONDS     minimum coexistence test duration\n  --ble-seconds BLE_SECONDS\n                        minimum BLE endurance time".
usageError message = S.die 2 "{usage}\nradio_ota.sol: error: {message}".
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "mac" "" CLI.One, CLI.Option "reference" "" CLI.One,
  CLI.Option "observer" "" CLI.One, CLI.Option "restarts" "" CLI.One, CLI.Option "ssid" "" CLI.One,
  CLI.Option "address" "" CLI.One, CLI.Option "open" "" CLI.Switch, CLI.Option "reconnect" "" CLI.Switch,
  CLI.Option "seconds" "" CLI.One, CLI.Option "ble-seconds" "" CLI.One].
isHex c = (c >= 48 and c <= 57) or (c >= 97 and c <= 102).
isFile path = ProcessResult code _ _ = unwrap (Proc.runNow (ProcessSpec ["test", "-f", path] "" [] "" 0)); code == 0.

validatedObserver profile mac arg =
  if String.len mac != 12 or not (List.all isHex (String.codes mac)) then usageError "Expected a 12-digit MAC"
  else if (profile == "ble" or profile == "coex") and arg == "" then usageError "--observer is required for BLE and coex"
  else if arg == "" then "" else S.resolvePath arg.

validateNetwork profile observer ssid address =
  if observer != "" and not (isFile observer) then usageError "--observer must be a file"
  else if (profile == "wifi-sta" or profile == "coex") and (ssid == "" or address == "") then usageError "--ssid and --address are required for station and coex"
  else if Bytes.len (S.bytesOf ssid) > 32 or String.contains (String.fromCode 0) ssid then usageError "The SSID must have at most 32 bytes with no NUL"
  else Unit.

validateTiming restarts bleSeconds seconds =
  if restarts < 0 then usageError "--restarts must be nonnegative"
  else if bleSeconds < 0 then usageError "--ble-seconds must be nonnegative"
  else if seconds <= 0 then usageError "--seconds must be positive"
  else Unit.

options parsed port profile image =
  mac = String.lower (CLI.valueOr "" "mac" parsed);
  reference = CLI.valueOr "" "reference" parsed;
  missing = List.filter (fn n -> CLI.values n parsed == []) ["mac", "reference"];
  _ = (if missing != [] then usageError "the following arguments are required: {String.join ", " (List.map (fn n -> "--{n}") missing)}" else Unit);
  _ = (if not (List.has profile ["ble","wifi","wifi-sta","coex"]) then usageError "argument profile: invalid choice: '{profile}' (choose from ble, wifi, wifi-sta, coex)" else Unit);
  addressText = CLI.valueOr "" "address" parsed;
  address = (if addressText == "" then "" else case S.ipv4 addressText of Ok ip -> S.dotted ip | Err e -> usageError "argument --address: {e}");
  restarts = S.intOption usageError "restarts" 3 parsed;
  seconds = S.intOption usageError "seconds" 1800 parsed;
  bleSeconds = S.intOption usageError "ble-seconds" 0 parsed;
  ssid = CLI.valueOr "" "ssid" parsed;
  observerArg = CLI.valueOr "" "observer" parsed;
  observer = validatedObserver profile mac observerArg;
  validateNetwork profile observer ssid address >>
  validateTiming restarts bleSeconds seconds >>
  { port = port, profile = profile, image = image, mac = mac, reference = reference, observer = observer,
    restarts = restarts, ssid = ssid, address = address, openNetwork = CLI.flag "open" parsed,
    reconnect = CLI.flag "reconnect" parsed, seconds = seconds, bleSeconds = bleSeconds }.

entry : unsafe Unit -> Unit .
entry u = case args Unit of
    ["scan", port] -> checkScan port ""
  | ["scan", port, ssid] -> checkScan port ssid
  | argv -> parsed = (case CLI.parse specs argv of Ok p -> p | Err e -> usageError e);
      if CLI.flag "help" parsed then print help else
      case CLI.operands parsed of
          [port, profile, image] -> runOta (options parsed port profile image)
        | more -> if List.len more > 3 then usageError "unrecognized arguments: {String.join " " (List.drop 3 more)}"
                  else usageError "the following arguments are required: {String.join ", " (List.drop (List.len more) ["port","profile","image"])}".

>! entry Unit.
