# ota_slot.sol: stage and select C3 apps on the two-slot partitions-ota.csv
# layout (IDF 5.3). The Sol port of ota_slot.py (29 November 2026). From this
# directory, with ESP-IDF's environment active:
#
#   fpr sol ota_slot.sol PORT [--reference FULL_BACKUP] status
#   fpr sol ota_slot.sol PORT [--reference FULL_BACKUP] provision-journal BACKUP
#   fpr sol ota_slot.sol PORT [--reference FULL_BACKUP] backup {0,1} OUTPUT
#   fpr sol ota_slot.sol PORT [--reference FULL_BACKUP] install {0,1} IMAGE [--replace-backup FILE]
#   fpr sol ota_slot.sol PORT [--reference FULL_BACKUP] select {0,1}
#
# The Python drove esptool's library over one connection. This drives the
# esptool command line (ESPTOOL names it; see check_board.sol) as a chain of
# runs that keeps the C3 in its downloader between them: the first run resets
# into the ROM loader and reads the security information, later runs reuse
# the flasher stub (--before no_reset --after no_reset_stub), and a last run
# hard-resets the C3, on failure too, as the Python's `finally` did.
# - flash_md5sum comparisons are `verify_flash` (the stub's MD5 on the device);
# - writes are `write_flash` (compressed; esptool checks the written MD5);
# - reads are `read_flash`.
# The partition tables come from ESP-IDF's gen_esp32part.py (as the Python's
# import of it), so IDF_PATH must be set. The board directory (for the CSV
# files) is found from the command line; FPR_C3_BOARD overrides it.
# Exit status: 0 done, 1 failure, 2 usage.
unsafe program.
CB = use "./check_board".

sector = 4096.
erasedWord = 4294967295.
flashSize = 4194304.

u8At i b = case Bytes.u8 i b of Some v -> v | None -> 0 - 1.
u16At i b = case Bytes.u16le i b of Some v -> v | None -> 0 - 1.
u32At i b = case Bytes.u32le i b of Some v -> v | None -> 0 - 1.
hexOf n = if n < 16 then String.sub "0123456789abcdef" n 1 else hexOf (n / 16) + String.sub "0123456789abcdef" (n % 16) 1.

# ---- pure parts -----------------------------------------------------------------
# zlib.crc32(data, start): CRC-32 continued from `start`
crc32From start data =
  step c byte = List.fold (fn x k -> if band x 1 == 1 then bxor (x / 2) 3988292384 else x / 2) (bxor c byte) (CB.upto 8);
  bxor 4294967295 (List.fold step (bxor start 4294967295) (Bytes.toList data)).

ffBlock = CB.bytesFrom (List.map (fn i -> 255) (CB.upto sector)).
ffBytes n = Bytes.concat (List.append (List.map (fn i -> ffBlock) (CB.upto (n / sector))) [CB.sliceB 0 (n % sector) ffBlock]).
# every byte 0xFF
isErased b =
  n = Bytes.len b;
  whole = List.all (fn i -> CB.sliceB (i * sector) sector b == ffBlock) (CB.upto (n / sector));
  whole and CB.sliceB (n - n % sector) (n % sector) b == CB.sliceB 0 (n % sector) ffBlock.

# XOR of `len` bytes from `start`, four at a time
xorBytes start len b =
  words = List.fold (fn acc i -> bxor acc (u32At (start + 4 * i) b)) 0 (CB.upto (len / 4));
  folded = bxor (bxor (band words 255) (band (words / 256) 255)) (bxor (band (words / 65536) 255) (band (words / 16777216) 255));
  List.fold (fn acc i -> bxor acc (u8At (start + len - len % 4 + i) b)) folded (CB.upto (len % 4)).

# The segments from `pos`: Ok ((addr, start, size) list, position after them)
segmentsFrom count pos b acc =
  if count == 0 then Ok (List.rev acc, pos)
  else if pos + 8 > Bytes.len b then Err "unpack requires a buffer of 8 bytes"
  else
    addr = u32At pos b;
    size = u32At (pos + 4) b;
    actual = Numeric.min size (Numeric.max 0 (Bytes.len b - pos - 8));
    if actual < size then Err "End of file reading segment 0x{hexOf addr}, length {size} (actual length {actual})"
    else segmentsFrom (count - 1) (pos + 8 + size) b ((addr, pos + 8, size) :: acc).

isFlashAddr addr = (1107296256 <= addr and addr < 1115684864) or (1006632960 <= addr and addr < 1015021568).

# esptool's ESP32C3FirmwareImage checks as ota_slot.py's image_size made them:
# Ok (the image length with its SHA-256 digest) or Err
imageSize data revision =
  if Bytes.len data < 8 then Err "unpack requires a buffer of 8 bytes"
  else if u8At 0 data != 233 then Err "Invalid firmware image magic=0x{hexOf (u8At 0 data)}"
  else if Bytes.len data < 24 then Err "unpack requires a buffer of 16 bytes"
  else
    count = u8At 1 data;
    chipId = u16At 12 data;
    minRevFull = u16At 15 data;
    maxRevFull = u16At 17 data;
    appendDigest = u8At 23 data;
    if appendDigest != 0 and appendDigest != 1 then Err "('Invalid value for append_digest field (0x%02x). Should be 0 or 1.', {appendDigest})"
    else case segmentsFrom count 24 data [] of
      Err why -> Err why
    | Ok (segments, pos) ->
        at = pos + 15 - pos % 16;
        if at >= Bytes.len data then Err "ord() expected a character, but string of length 0 found"
        else
          checksum = u8At at data;
          end = at + 1;
          stored = CB.sliceB end (Numeric.min 32 (Bytes.len data - end)) data;
          digestOk = appendDigest == 1 and stored == Sha256.bytes (CB.sliceB 0 end data);
          calculated = List.fold (fn acc seg -> (addr, start, size) = seg; bxor acc (xorBytes start size data)) 239 segments;
          first = (case segments of (addr, start, size) :: rest -> Some (addr, start, size) | [] -> None);
          descriptor = (case first of Some (addr, start, size) -> isFlashAddr addr and size >= 4 and CB.sliceB start 4 data == CB.bytesFrom [50, 84, 205, 171] | None -> False);
          if List.len segments > 16 then Err "Invalid segment count {List.len segments} (max 16). Usually this indicates a linker script problem."
          else if chipId != 5 or appendDigest != 1 or not digestOk or checksum != calculated or not descriptor then
            Err "Expected an intact ESP32-C3 flash application with an IDF app descriptor"
          else if revision < minRevFull or (maxRevFull != 0 and revision > maxRevFull) then Err "Image chip revision constraints exclude this C3"
          else Ok (end + 32).

# The OTA selector in the two otadata sectors: Ok (active slot, sequence,
# copy index or -1 when erased)
selection metadata =
  copies = List.concat (List.map (fn index ->
      base = index * sector;
      seq = u32At base metadata;
      state = u32At (base + 24) metadata;
      crc = u32At (base + 28) metadata;
      if seq == 0 or seq == erasedWord or crc != crc32From erasedWord (Bytes.putU32le seq) then []
      else if state == 3 or state == 4 then [] # invalid or aborted
      else if state != 2 and state != erasedWord then [(seq, index, True)]
      else [(seq, index, False)]) [0, 1]);
  # the Python raised on a pending copy
  if List.any (fn c -> (s, i, pending) = c; pending) copies then Err "OTA verification is pending or the selection state is unknown"
  else validSelection metadata copies.
validSelection metadata copies = case copies of
    [] -> if Bytes.len metadata == 2 * sector and isErased metadata then Ok (0, 0, 0 - 1) else Err "No valid OTA selector in the existing metadata"
  | _ ->
      best = List.fold (fn acc c -> (s, i, p) = c; (bs, bi) = acc; if s > bs or (s == bs and i > bi) then (s, i) else (bs, bi)) (0 - 1, 0 - 1) copies;
      (seq, index) = best;
      Ok ((seq - 1) % 2, seq, index).

# One otadata sector selecting `seq`: the entry, then erased bytes
otaSector seq = Bytes.concat [Bytes.putU32le seq, CB.bytesFrom (List.map (fn i -> 0) (CB.upto 20)),
  Bytes.putU32le erasedWord, Bytes.putU32le (crc32From erasedWord (Bytes.putU32le seq)), ffBytes (sector - 32)].

# the next sequence whose slot is `target`
nextSequence seq target = n = seq + 1; if (n - 1) % 2 != target then n + 1 else n.

# the bytes before the first NUL
takeUntilNul xs = case xs of [] -> [] | c :: rest -> if c == 0 then [] else c :: takeUntilNul rest.
# text without its trailing newlines
chomp t = if String.endsWith "\n" t then chomp (String.slice t 0 (String.len t - 1)) else t.

# A binary partition table: (name, offset, size) for each entry
partitions table = List.concat (List.map (fn i ->
    base = i * 32;
    if u8At base table != 170 or u8At (base + 1) table != 80 then [] else
      raw = Bytes.toList (CB.sliceB (base + 12) 16 table);
      name = strJoin "" (List.map String.fromCode (takeUntilNul raw));
      [(name, u32At (base + 4) table, u32At (base + 8) table)]) (CB.upto (Bytes.len table / 32))).
partition name parts = case List.filter (fn p -> (n, o, s) = p; n == name) parts of
    p :: _ -> p
  | [] -> CB.die 1 "No partition {name}".

# ---- the device -----------------------------------------------------------------
Session = Record { port : String, tmp : String, board : String }.

# a last run that hard-resets the C3 (the Python's stub.hard_reset())
resetChip ses = Proc.streamNow (ProcessSpec (CB.esptoolArgv ses.port "no_reset" "hard_reset" ["read_mac"]) "" [] "" 0).
failOta ses message = _ = resetChip ses; CB.die 1 message.

# an esptool run on the downloader left by the previous one: its output, on
# the terminal too
espRun ses rest =
  argv = CB.esptoolArgv ses.port "no_reset" "no_reset_stub" rest;
  case Proc.runNow (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult code out err) -> _ = print (chomp (out + err)); (code, out + err)
  | Err why -> failOta ses "esptool did not run ({strJoin " " argv}): {why}".
espMust ses rest = (code, out) = espRun ses rest; if code == 0 then out else failOta ses "esptool exited {code}: {strJoin " " rest}".

tmpName ses label = "{ses.tmp}/{label}-{Sys.nextId Unit}.bin".
readFlash ses offset size =
  path = tmpName ses "read";
  _ = espMust ses ["read_flash", "0x{hexOf offset}", "0x{hexOf size}", path];
  case CB.readFileBytes path of
    Ok b -> if Bytes.len b == size then b else failOta ses "read_flash gave {Bytes.len b} bytes, expected {size}"
  | Err why -> failOta ses "{path}: {why}".
stage ses data = path = tmpName ses "data"; case CB.createFileNow path data of Ok u -> path | Err why -> failOta ses "{path}: {why}".
# flash_md5sum(offset, len(data)) == md5(data), on the device
matches ses offset data =
  (code, out) = espRun ses ["verify_flash", "0x{hexOf offset}", stage ses data];
  if code == 0 then True
  else if String.contains "digest mismatch" out then False
  else failOta ses "esptool verify_flash exited {code}".
# write_flash erases the sectors covering the data and checks its MD5
program ses offset data = _ = espMust ses ["write_flash", "0x{hexOf offset}", stage ses data]; Unit.

csvTable ses name =
  idf = (case Env.get "IDF_PATH" of Ok (EnvText v) -> (if v == "" then failOta ses "IDF_PATH is not set" else v) | _ -> failOta ses "IDF_PATH is not set");
  out = tmpName ses "table";
  argv = ["{idf}/components/partition_table/gen_esp32part.py", "--quiet", "{ses.board}/{name}", out];
  case Proc.runNow (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 o e) -> (case CB.readFileBytes out of Ok b -> b | Err why -> failOta ses "{out}: {why}")
  | Ok (ProcessResult code o e) -> failOta ses "gen_esp32part exited {code}: {e}{o}"
  | Err why -> failOta ses "gen_esp32part: {why}".

checkedSize ses data revision = case imageSize data revision of Ok n -> n | Err why -> failOta ses why.

provision ses revision backupPath =
  before = (case CB.readFileBytes backupPath of Ok b -> b | Err why -> failOta ses "{backupPath}: {why}");
  _ = (if Bytes.len before != flashSize then failOta ses "Expected a full 4 MiB pre-migration backup" else Unit);
  _ = (if not (matches ses 0 before) then failOta ses "Live flash differs from the supplied backup" else Unit);
  oldTable = csvTable ses "partitions-ota.csv";
  newTable = csvTable ses "partitions-journal.csv";
  _ = (if CB.sliceB 32768 (Bytes.len oldTable) before != oldTable then failOta ses "Expected the original partitions-ota.csv layout" else Unit);
  _ = (if not (isErased (CB.sliceB 2621440 65536 before)) then failOta ses "The proposed journal space is occupied" else Unit);
  _ = List.map (fn range -> (start, end) = range; app = CB.sliceB start (end - start) before;
        if isErased app then 0 else checkedSize ses app revision) [(65536, 1376256), (1376256, 2621440)];
  sectorBytes = Bytes.concat [newTable, CB.sliceB (32768 + Bytes.len newTable) (36864 - 32768 - Bytes.len newTable) before];
  _ = program ses 32768 sectorBytes;
  _ = (if readFlash ses 32768 4096 != sectorBytes then failOta ses "Journal partition table verification failed" else Unit);
  _ = List.map (fn range -> (start, end) = range;
        if matches ses start (CB.sliceB start (end - start) before) then Unit else failOta ses "Data outside the partition table changed") [(0, 32768), (36864, flashSize)];
  print "Reserved 64 KiB. All bytes outside the partition table match the backup.".

# A device-side digest avoids a slow USB transfer when an exact backup is
# available. A different or truncated backup is never trusted.
readSlot ses part reference =
  (name, offset, size) = part;
  cached = (if reference == "" then None else
    case CB.readFileBytes reference of
      Err why -> failOta ses "{reference}: {why}"
    | Ok whole ->
        piece = CB.sliceB (Numeric.min offset (Bytes.len whole)) (Numeric.max 0 (Numeric.min size (Bytes.len whole - offset))) whole;
        if Bytes.len piece == size and matches ses offset piece then Some piece else None);
  case cached of Some b -> b | None -> readFlash ses offset size.

Request = Record { command : String, slot : Int, path : String, replaceBackup : String, reference : String }.

operate ses revision req =
  if req.command == "provision-journal" then provision ses revision req.path else operateTable ses revision req.

operateTable ses revision req =
  otaTable = csvTable ses "partitions-ota.csv";
  live = readFlash ses 32768 (Bytes.len otaTable);
  table = (if live == otaTable then otaTable else
    journalTable = csvTable ses "partitions-journal.csv";
    if live != journalTable then failOta ses "Unrecognized partition table" else journalTable);
  parts = partitions table;
  (otaName, otaOffset, otaSize) = partition "otadata" parts;
  metadata = readFlash ses otaOffset otaSize;
  (active, seq, index) = (case selection metadata of Ok s -> s | Err why -> failOta ses why);
  _ = print "Selected OTA slot {active}, sequence {seq}";
  if req.command == "status" then Unit else operateSlot ses revision req parts (otaOffset, otaSize) (active, seq, index).

operateSlot ses revision req parts ota selected =
  (active, seq, index) = selected;
  target = req.slot;
  part = partition "app{target}" parts;
  old = readSlot ses part req.reference;
  if req.command == "backup" then
    (case CB.createFileNow req.path old of
      Err why -> failOta ses "{req.path}: {why}"
    | Ok u -> print "Saved slot {target}, SHA-256 {CB.sha256Hex old}")
  else
    next = nextSequence seq target;
    _ = (if target != active and next >= erasedWord then failOta ses "OTA sequence exhausted" else Unit);
    _ = (if req.command == "install" then install ses revision req parts part old active else checkedSize ses old revision);
    if target == active then Unit else reselect ses ota index target next.

install ses revision req parts part old active =
  (partName, partOffset, partSize) = part;
  if req.slot == active then failOta ses "Install requires the inactive OTA slot" else
    # IDF may fall back from a damaged selected image to the other slot.
    _ = checkedSize ses (readSlot ses (partition "app{active}" parts) req.reference) revision;
    data = (case CB.readFileBytes req.path of Ok b -> b | Err why -> failOta ses "{req.path}: {why}");
    _ = (if Bytes.len data > partSize or checkedSize ses data revision != Bytes.len data then
           failOta ses "App size does not match its checksummed image length or slot capacity" else Unit);
    if CB.sliceB 0 (Bytes.len data) old == data then 0 else
      replaced = (if req.replaceBackup == "" then False else
        case CB.readFileBytes req.replaceBackup of Ok b -> b == old | Err why -> failOta ses "{req.replaceBackup}: {why}");
      _ = (if not (isErased old) and not replaced then failOta ses "Nonempty inactive slot requires its exact full-slot --replace-backup" else Unit);
      _ = program ses partOffset data;
      0.

reselect ses ota index target next =
  (otaOffset, otaSize) = ota;
  copy = (if index < 0 then 0 else 1 - index);
  _ = program ses (otaOffset + copy * sector) (otaSector next);
  _ = (case selection (readFlash ses otaOffset otaSize) of
      Ok (a, s, i) -> if a != target or s != next then failOta ses "Boot selection did not verify" else Unit
    | Err why -> failOta ses "Boot selection did not verify");
  print "Selected OTA slot {target}, sequence {next}".

# "Chip is ESP32-C3 (QFN32) (revision v0.4)" -> 4 (major * 100 + minor)
revisionOf out = case List.filter (String.startsWith "Chip is ") (String.lines out) of
    line :: _ ->
      at = String.indexOf "(revision v" line;
      if at < 0 then None else
        rest = String.slice line (at + 11) (String.len line);
        close = String.indexOf ")" rest;
        parts = String.split 46 (if close < 0 then "" else String.slice rest 0 close);
        (case parts of
          [major, minor] -> (case (Try.parseInt major, Try.parseInt minor) of (Ok a, Ok b) -> Some (a * 100 + b) | _ -> None)
        | _ -> None)
  | [] -> None.

runOta port req =
  board = CB.scriptDir "ota_slot.sol";
  ses = { port = port, tmp = tempDir "c3-ota", board = board };
  # Connect through a reset into the ROM loader and stay there.
  argv = CB.esptoolArgv port "default_reset" "no_reset" ["--no-stub", "get_security_info"];
  (code, out) = (case Proc.runNow (ProcessSpec argv "" [] "" 0) of
      Ok (ProcessResult c o e) -> _ = print (chomp (o + e)); (c, o + e)
    | Err why -> CB.die 1 "esptool did not run ({strJoin " " argv}): {why}");
  _ = (if code != 0 then CB.die 1 "esptool exited {code}: get_security_info" else Unit);
  lines = String.lines out;
  revision = (case revisionOf out of Some r -> r | None -> CB.die 1 "esptool reported no chip revision");
  _ = (if not (List.has "Secure Boot: Disabled" lines) or not (List.has "Flash Encryption: Disabled" lines) then
         CB.die 1 "Expected an unencrypted development C3 with secure boot disabled" else Unit);
  _ = operate ses revision req;
  case resetChip ses of
    Ok 0 -> Unit
  | Ok c -> CB.die 1 "esptool hard reset exited {c}"
  | Err why -> CB.die 1 "esptool hard reset: {why}".

usage = "usage: fpr sol ota_slot.sol [-h] [--reference REFERENCE] port \{status,provision-journal,backup,install,select} ...".
help = usage + "\n\nStage and select C3 apps on the two-slot partitions-ota.csv layout (IDF 5.3).\n\n" +
  "positional arguments:\n  port\n  \{status,provision-journal,backup,install,select}\n" +
  "    status\n    provision-journal BACKUP   reserve the erased 64 KiB tail of slot 1\n" +
  "    backup \{0,1} OUTPUT\n    install \{0,1} IMAGE [--replace-backup REPLACE_BACKUP]\n" +
  "    select \{0,1}               select an existing application, including for rollback\n\n" +
  "options:\n  -h, --help            show this help message and exit\n" +
  "  --reference REFERENCE use matching slot bytes from this full flash backup after device-side verification\n\n" +
  "environment:\n  ESPTOOL       the esptool command (default esptool.py)\n  IDF_PATH      ESP-IDF, for gen_esp32part.py\n" +
  "  FPR_C3_BOARD  this board directory, when it cannot be found from the command line".
bad message = CB.usageError usage "ota_slot.sol" message.

commands = ["status","provision-journal","backup","install","select"].
slotOf text = if text == "0" then 0 else if text == "1" then 1 else bad "argument slot: invalid choice: '{text}' (choose from 0, 1)".

# options before the command belong to the main parser, after it to the command's
splitOptions argv name acc = case argv of
    [] -> (List.rev acc, "")
  | a :: rest ->
      if a == name then (case rest of v :: more -> (List.append (List.rev acc) more, v) | [] -> bad "argument {name}: expected one argument")
      else if String.startsWith "{name}=" a then (List.append (List.rev acc) rest, String.slice a (String.len name + 1) (String.len a))
      else splitOptions rest name (a :: acc).

main argv =
  _ = (if List.has "-h" argv or List.has "--help" argv then CB.helpExit help else Unit);
  firstCommand = List.fold (fn acc i -> if acc < 0 and List.has (argv ! i) commands then i else acc) (0 - 1) (CB.upto (List.len argv));
  head = (if firstCommand < 0 then argv else List.take firstCommand argv);
  tail = (if firstCommand < 0 then [] else List.drop firstCommand argv);
  (mainArgs, reference) = splitOptions head "--reference" [];
  port = (case mainArgs of [p] -> (if String.startsWith "-" p then bad "unrecognized arguments: {p}" else p) | [] -> bad "the following arguments are required: port, command" | more -> bad "argument command: invalid choice: '{more ! 1}' (choose from 'status', 'provision-journal', 'backup', 'install', 'select')");
  (commandArgs, replaceBackup) = (case tail of "install" :: rest -> splitOptions rest "--replace-backup" [] | _ :: rest -> (rest, "") | [] -> bad "the following arguments are required: command");
  _ = (case List.filter (String.startsWith "-") commandArgs of [] -> Unit | f :: _ -> bad "unrecognized arguments: {f}");
  command = tail ! 0;
  req = { command = command, slot = 0, path = "", replaceBackup = replaceBackup, reference = reference };
  second = (if command == "backup" then "output" else "image");
  req2 = (if command == "status" then (case commandArgs of [] -> req | extra -> bad "unrecognized arguments: {strJoin " " extra}")
    else if command == "provision-journal" then (case commandArgs of [b] -> { req | path = b } | [] -> bad "the following arguments are required: backup" | extra -> bad "unrecognized arguments: {strJoin " " (List.drop 1 extra)}")
    else if command == "select" then (case commandArgs of [s] -> { req | slot = slotOf s } | [] -> bad "the following arguments are required: slot" | extra -> bad "unrecognized arguments: {strJoin " " (List.drop 1 extra)}")
    else (case commandArgs of
        [s, p] -> { req | slot = slotOf s, path = p }
      | [s] -> bad "the following arguments are required: {second}"
      | [] -> bad "the following arguments are required: slot, {second}"
      | extra -> bad "unrecognized arguments: {strJoin " " (List.drop 2 extra)}"));
  runOta port req2.

>! main (args Unit).
