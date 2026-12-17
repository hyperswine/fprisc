# Stage or undo the P4 flash bench layout using a verified full-device backup.
# The Sol port of flash_bench.py.
#
#   fpr sol machine/builtin/esp32p4/baremetal/flash_bench.sol {plan,install,replace,restore} BACKUP SHA256
#       [--port PORT] [--mac MAC] [--image IMAGE] [--previous PREVIOUS]
#
# BACKUP is the original 32 MiB flash image and SHA256 the file holding its
# SHA-256. `plan` only checks the files. install, replace and restore need
# --port and --mac (12 hex digits from the originally backed-up P4); install
# and replace need --image, replace also --previous (the image now in the slot).
#
# The Python drove esptool's library over one connection. This drives the
# esptool command line (ESPTOOL, see check.sol) as a chain of runs that keeps
# the P4 in its downloader: the first resets into the ROM loader and reads the
# security information and MAC, later runs reuse the flasher stub (--before
# no_reset --after no_reset_stub), and the P4 stays in the stub at the end, as
# before (check_flash.sol resets it). flash_md5sum comparisons are verify_flash
# (the device's MD5), writes are write_flash (compressed; esptool checks the
# written MD5), reads read_flash and the erase erase_region. The flash outside
# the test ranges is compared in 64 KiB pieces: each piece must match its bytes
# from before the change, which are the backup's where they still match and a
# read of the flash where they do not. Restore ends with an RTS reset on the
# open port (serial_lines.c, see check.sol) and waits for the factory app.
# Exit status: 0 done, 1 failure, 2 usage.
unsafe program.
C = use "check".
CLI = use "../../../../sol/lib/cli".

flashBytes = 33554432.
sector = 4096.
table = 32768.
tableBytes = 3072.
slot = 13697024.
slotSize = 1048576.
selector = 14745600.
journal = 14811136.
journalSize = 65536.
scratch = 14876672.
testEnd = scratch + sector.
erasedWord = 4294967295.
partSize = 32.
tableMd5 = C.bytesFrom (List.append [235, 235] (List.map (fn i -> 255) (C.upto 14))).
original = [(1, 2, 36864, 24576, C.bytesOf "nvs"), (1, 1, 61440, 4096, C.bytesOf "phy_init"),
  (0, 0, 65536, 4194304, C.bytesOf "factory"), (1, 129, 4259840, 8388608, C.bytesOf "storage")].
benchRows = [(0, 16, slot, slotSize, C.bytesOf "fpr_p4_bench"), (1, 0, selector, 2 * sector, C.bytesOf "otadata"),
  (1, 64, journal, journalSize, C.bytesOf "fprjournal"), (1, 65, scratch, sector, C.bytesOf "fprscratch")].

fail message = C.die 1 message.
u8At i b = case Bytes.u8 i b of Some v -> v | None -> 0 - 1.
u16At i b = case Bytes.u16le i b of Some v -> v | None -> 0 - 1.
u32At i b = case Bytes.u32le i b of Some v -> v | None -> 0 - 1.
ffBlock = C.bytesFrom (List.map (fn i -> 255) (C.upto sector)).
# n bytes of 0xFF
ffBytes n = Bytes.concat (List.append (List.map (fn i -> ffBlock) (C.upto (n / sector))) [C.sliceB 0 (n % sector) ffBlock]).
zeros n = C.bytesFrom (List.map (fn i -> 0) (C.upto n)).
# data[start:end] with Python's clamping
cut start end b = s = Numeric.min start (Bytes.len b); e = Numeric.max s (Numeric.min end (Bytes.len b)); C.sliceB s (e - s) b.

# ---- MD5 (RFC 1321): Sol has none; the partition table's digest row needs it ----
md5K = [3614090360, 3905402710, 606105819, 3250441966, 4118548399, 1200080426, 2821735955, 4249261313,
  1770035416, 2336552879, 4294925233, 2304563134, 1804603682, 4254626195, 2792965006, 1236535329,
  4129170786, 3225465664, 643717713, 3921069994, 3593408605, 38016083, 3634488961, 3889429448,
  568446438, 3275163606, 4107603335, 1163531501, 2850285829, 4243563512, 1735328473, 2368359562,
  4294588738, 2272392833, 1839030562, 4259657740, 2763975236, 1272893353, 4139469664, 3200236656,
  681279174, 3936430074, 3572445317, 76029189, 3654602809, 3873151461, 530742520, 3299628645,
  4096336452, 1126891415, 2878612391, 4237533241, 1700485571, 2399980690, 4293915773, 2240044497,
  1873313359, 4264355552, 2734768916, 1309151649, 4149444226, 3174756917, 718787259, 3951481745].
md5S = List.concat [List.concat (List.map (fn i -> [7, 12, 17, 22]) (C.upto 4)), List.concat (List.map (fn i -> [5, 9, 14, 20]) (C.upto 4)),
  List.concat (List.map (fn i -> [4, 11, 16, 23]) (C.upto 4)), List.concat (List.map (fn i -> [6, 10, 15, 21]) (C.upto 4))].
md5Rounds = List.map (fn i -> (i, md5K ! i, md5S ! i,
    (if i < 16 then i else if i < 32 then (5 * i + 1) % 16 else if i < 48 then (3 * i + 5) % 16 else (7 * i) % 16))) (C.upto 64).
word32 = 4294967296.
pow2 n = List.fold (fn acc i -> acc * 2) 1 (C.upto n).
rotl x n = band (bor (x * pow2 n) (x / pow2 (32 - n))) erasedWord.
md5Step words state round =
  (a, b, c, d) = state; (i, k, s, g) = round;
  f = (if i < 16 then bor (band b c) (band (bxor b erasedWord) d)
    else if i < 32 then bor (band d b) (band (bxor d erasedWord) c)
    else if i < 48 then bxor b (bxor c d)
    else bxor c (bor b (bxor d erasedWord)));
  t = (a + f + k + words ! g) % word32;
  (d, (b + rotl t s) % word32, b, c).
md5Block padded state base =
  words = List.map (fn j -> u32At (base + 4 * j) padded) (C.upto 16);
  (a, b, c, d) = state;
  (a2, b2, c2, d2) = List.fold (md5Step words) state md5Rounds;
  ((a + a2) % word32, (b + b2) % word32, (c + c2) % word32, (d + d2) % word32).
md5 data =
  n = Bytes.len data;
  padded = Bytes.concat [data, C.bytesFrom [128], zeros ((119 - n % 64) % 64), Bytes.putU64le (n * 8)];
  (a, b, c, d) = List.fold (md5Block padded) (1732584193, 4023233417, 2562383102, 271733878) (List.map (fn i -> i * 64) (C.upto (Bytes.len padded / 64)));
  Bytes.concat [Bytes.putU32le a, Bytes.putU32le b, Bytes.putU32le c, Bytes.putU32le d].

# ---- the files --------------------------------------------------------------------
# a whole file's bytes, now (an immediate read)
readFileBytes path = case Stream.openRead path 1048576 of
    Err why -> fail why
  | Ok reader ->
      (result, next) = Stream.foldChunks (fn acc b -> b :: acc) [] reader;
      _ = Stream.closeRead next;
      (case result of Ok parts -> Bytes.concat (List.rev parts) | Err why -> fail "{path}: {why}").
readFileText path = case Utf8.decode (readFileBytes path) of Ok t -> t | Err why -> fail "{path}: {why}".

backupImage path digestPath =
  data = readFileBytes path;
  _ = (if Bytes.len data != flashBytes then fail "Expected the original 32 MiB flash backup" else Unit);
  _ = (if Hex.encode (Sha256.bytes data) != String.trim (readFileText digestPath) then fail "Backup SHA-256 mismatch" else Unit);
  _ = (if C.sliceB slot (testEnd - slot) data != ffBytes (testEnd - slot) then fail "The proposed test allocation is occupied" else Unit);
  data.

# label.rstrip(b"\0")
stripNul b = n = Bytes.len b; if n > 0 and u8At (n - 1) b == 0 then stripNul (C.sliceB 0 (n - 1) b) else b.
# Python's repr of the partition fields
reprFields fields = "[" + strJoin ", " (List.map (fn f -> (kind, subtype, offset, size, label) = f;
    "({kind}, {subtype}, {offset}, {size}, {C.reprBytes label})") fields) + "]".
packRow row = (kind, subtype, offset, size, label) = row;
  Bytes.concat [Bytes.putU16le 20650, C.bytesFrom [kind, subtype], Bytes.putU32le offset, Bytes.putU32le size,
    cut 0 16 label, zeros (16 - Numeric.min 16 (Bytes.len label)), Bytes.putU32le 0].

# the original table's entries up to its digest row: (row offset, fields)
scanTable old at fields =
  if at >= tableBytes then fail "No original partition table digest" else
  row = C.sliceB at partSize old;
  if C.sliceB 0 16 row == tableMd5 then
    (if C.sliceB 16 16 row != md5 (C.sliceB 0 at old) then fail "Invalid original partition table digest" else (at, List.rev fields))
  else if u16At 0 row != 20650 or u32At 28 row != 0 then fail "Expected original unencrypted partition entries"
  else scanTable old (at + partSize) ((u8At 2 row, u8At 3 row, u32At 4 row, u32At 8 row, stripNul (C.sliceB 12 16 row)) :: fields).

# (the original table sector, the bench table sector)
tableSector data =
  old = C.sliceB table sector data;
  (at, fields) = scanTable old 0 [];
  _ = (if fields != original then fail "Unexpected original P4 partition layout: {reprFields fields}" else Unit);
  rest = tableBytes - at - partSize;
  _ = (if C.sliceB (at + partSize) rest old != ffBytes rest then fail "Original table has unexpected bytes after its digest" else Unit);
  entries = Bytes.concat (List.map packRow (List.append fields benchRows));
  body = Bytes.concat [entries, tableMd5, md5 entries];
  (old, Bytes.concat [body, ffBytes (Numeric.max 0 (tableBytes - Bytes.len body)), C.sliceB tableBytes (sector - tableBytes) old]).

# ---- the app image: esptool's ESP32P4FirmwareImage, as checked_app read it ----------
# XOR of `len` bytes from `start`, four at a time
xorBytes start len b =
  words = List.fold (fn acc i -> bxor acc (u32At (start + 4 * i) b)) 0 (C.upto (len / 4));
  folded = bxor (bxor (band words 255) (band (words / 256) 255)) (bxor (band (words / 65536) 255) (band (words / 16777216) 255));
  List.fold (fn acc i -> bxor acc (u8At (start + len - len % 4 + i) b)) folded (C.upto (len % 4)).

# the segments from `pos`: Ok ((addr, start, size) list, position after them) or Err
segmentsFrom count pos b acc =
  if count == 0 then Ok (List.rev acc, pos)
  else if pos + 8 > Bytes.len b then Err "unpack requires a buffer of 8 bytes"
  else
    addr = u32At pos b;
    size = u32At (pos + 4) b;
    actual = Numeric.min size (Numeric.max 0 (Bytes.len b - pos - 8));
    if actual < size then Err "End of file reading segment 0x{C.hexOf addr}, length {size} (actual length {actual})"
    else segmentsFrom (count - 1) (pos + 8 + size) b ((addr, pos + 8, size) :: acc).

appBad = "Expected a verified P4 Builtin flash bench image".
# The image, or a failure. esptool's loader errors are its messages; its
# chip-id warning is printed, as the library printed it.
checkedApp path =
  data = readFileBytes path;
  len = Bytes.len data;
  _ = (if len < 8 then fail "unpack requires a buffer of 8 bytes" else Unit);
  _ = (if u8At 0 data != 233 then fail "Invalid firmware image magic=0x{C.hexOf (u8At 0 data)}" else Unit);
  _ = (if len < 24 then fail "unpack requires a buffer of 16 bytes" else Unit);
  chipId = u16At 12 data;
  _ = (if chipId != 18 then print "Unexpected chip id in image. Expected 18 but value was {chipId}. Is this image for a different chip model?" else Unit);
  appendDigest = u8At 23 data;
  _ = (if appendDigest != 0 and appendDigest != 1 then fail "('Invalid value for append_digest field (0x%02x). Should be 0 or 1.', {appendDigest})" else Unit);
  (segments, pos) = (case segmentsFrom (u8At 1 data) 24 data [] of Ok r -> r | Err why -> fail why);
  at = pos + 15 - pos % 16;
  _ = (if at >= len then fail "ord() expected a character, but string of length 0 found" else Unit);
  checksum = u8At at data;
  end = at + 1;
  _ = (if List.len segments > 16 then fail "Invalid segment count {List.len segments} (max 16). Usually this indicates a linker script problem." else Unit);
  calculated = List.fold (fn acc seg -> (addr, start, size) = seg; bxor acc (xorBytes start size data)) 239 segments;
  mapped = List.filter (fn a -> 1073741824 <= a and a < 1140850688) (List.map (fn seg -> (a, s, n) = seg; a) segments);
  firstOk = (case segments of
      (addr, start, size) :: rest -> addr == 1073741856 and C.sliceB start (Numeric.min 4 size) data == C.bytesFrom [50, 84, 205, 171]
    | [] -> False);
  digestOk = appendDigest == 1 and cut end (end + 32) data == Sha256.bytes (C.sliceB 0 end data);
  if not firstOk or mapped != [1073741856, 1073807392] or u32At 4 data != 1341194240 or checksum != calculated
    or not digestOk or len != end + 32 or len > slotSize then fail appBad
  else data.

# zlib.crc32(data, start): CRC-32 continued from `start`
crc32From start data =
  step c byte = List.fold (fn x k -> if band x 1 == 1 then bxor (x / 2) 3988292384 else x / 2) (bxor c byte) (C.upto 8);
  bxor erasedWord (List.fold step (bxor start erasedWord) (Bytes.toList data)).
# the OTA selector sector choosing the test slot: sequence 1, state 0xFFFFFFFF
otaSelector = Bytes.concat [Bytes.putU32le 1, zeros 20, Bytes.putU32le erasedWord,
  Bytes.putU32le (crc32From erasedWord (Bytes.putU32le 1)), ffBytes (sector - 32)].

# ---- the device -------------------------------------------------------------------------
Session = Record { port : String, tmp : String }.

chomp t = if String.endsWith "\n" t then chomp (String.slice t 0 (String.len t - 1)) else t.
# an esptool run on the downloader the previous run left: (status, output);
# the output is printed unless quiet
espRun ses quiet rest =
  argv = C.esptoolArgv ses.port "no_reset" "no_reset_stub" rest;
  case Proc.runNow (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult code out err) -> _ = (if quiet then Unit else print (chomp (out + err))); (code, out + err)
  | Err why -> fail "esptool did not run ({strJoin " " argv}): {why}".
espMust ses rest = (code, out) = espRun ses False rest; if code == 0 then out else fail "esptool exited {code}: {strJoin " " rest}".

stage ses data = path = "{ses.tmp}/data-{Sys.nextId Unit}.bin";
  case Stream.openWrite path (Numeric.max 1 (Bytes.len data)) of
    Err why -> fail "{path}: {why}"
  | Ok writer ->
      (result, next) = Stream.writeChunk data writer;
      closed = Stream.closeWrite next;
      (case result of Err why -> fail "{path}: {why}" | Ok u -> (case closed of Ok v -> path | Err why -> fail "{path}: {why}")).

# verify_flash of each (offset, staged file), at most 100 files a run (each
# run holds its files open): True where the device's MD5 matched
verdicts out = lines = String.lines out;
  List.concat (List.map (fn i ->
      line = lines ! i;
      if not (String.startsWith "Verifying " line) then [] else
      at = String.indexOf " against " line;
      file = String.slice line (at + 9) (String.len line - 3);
      next = (if i + 1 < List.len lines then lines ! (i + 1) else "");
      if String.startsWith "-- verify OK" next then [(file, True)]
      else if String.startsWith "-- verify FAILED" next then [(file, False)] else []) (C.upto (List.len lines))).
verifyBatch ses pairs =
  (code, out) = espRun ses True (List.append ["verify_flash"] (List.concat (List.map (fn p -> (o, f) = p; [C.hex0x o, f]) pairs)));
  found = verdicts out;
  List.map (fn p -> (o, f) = p;
      case List.filter (fn v -> (vf, ok) = v; vf == f) found of
        (vf, ok) :: rest -> ok
      | [] -> _ = print (chomp out); fail "esptool verify_flash exited {code}") pairs.
verifyFiles ses pairs = if pairs == [] then [] else
  List.append (verifyBatch ses (List.take 100 pairs)) (verifyFiles ses (List.drop 100 pairs)).

# Python's assert_readback for each (offset, expected), in order
assertReadback ses checks =
  oks = verifyFiles ses (List.map (fn c -> (o, b) = c; (o, stage ses b)) checks);
  case List.filter (fn p -> (c, ok) = p; not ok) (List.map (fn i -> (checks ! i, oks ! i)) (C.upto (List.len checks))) of
    ((o, b), ok) :: rest -> fail "Live flash differs from expected bytes at {C.hex0x o}"
  | [] -> Unit.

readFlash ses offset size =
  path = "{ses.tmp}/read-{Sys.nextId Unit}.bin";
  _ = espMust ses ["read_flash", C.hex0x offset, C.hex0x size, path];
  b = readFileBytes path;
  if Bytes.len b == size then b else fail "read_flash gave {Bytes.len b} bytes, expected {size}".

# write_flash erases the sectors covering the data and checks its MD5
program ses offset data =
  (code, out) = espRun ses False ["write_flash", C.hex0x offset, stage ses data];
  if code == 0 then Unit
  else if String.contains "MD5 of file does not match" out then fail "Flash readback mismatch at {C.hex0x offset}"
  else fail "esptool exited {code}: write_flash {C.hex0x offset}".

# The flash outside the test ranges in 64 KiB pieces, with the bytes each held
# before the change: the backup's where the device still matches it, else read.
outsidePieces = List.concat (List.map (fn r -> (start, end) = r;
    List.map (fn i -> (start + i * 65536, Numeric.min 65536 (end - start - i * 65536))) (C.upto ((end - start + 65535) / 65536)))
  [(0, table), (table + sector, slot), (testEnd, flashBytes)]).
outsideTest ses backup =
  staged = List.map (fn p -> (o, n) = p; (o, n, stage ses (C.sliceB o n backup))) outsidePieces;
  oks = verifyFiles ses (List.map (fn p -> (o, n, f) = p; (o, f)) staged);
  List.map (fn i -> (o, n, f) = staged ! i; if oks ! i then (o, f) else (o, stage ses (readFlash ses o n))) (C.upto (List.len staged)).
outsideUnchanged ses before =
  if List.all (fn ok -> ok) (verifyFiles ses before) then Unit else fail "Unexpected change outside the P4 qualification ranges".

install ses backup old bench app =
  _ = assertReadback ses [(table, old), (0, C.sliceB 0 table backup), (65536, C.sliceB 65536 4194304 backup), (slot, C.sliceB slot (testEnd - slot) backup)];
  before = outsideTest ses backup;
  # Publish the selector and the table only after the app passes readback.
  _ = program ses slot app;
  _ = program ses selector otaSelector;
  _ = program ses table bench;
  _ = outsideUnchanged ses before;
  print "Verified temporary P4 flash bench layout and test app.".

replaceApp ses backup bench previous app =
  end = slot + (Bytes.len previous + sector - 1) / sector * sector;
  _ = assertReadback ses [(table, bench), (65536, C.sliceB 65536 4194304 backup), (selector, otaSelector), (slot, previous),
        (end, cut end (slot + slotSize) backup)];
  _ = program ses slot app;
  print "Verified replacement P4 test app. Partition table and selector retained.".

restore ses backup old bench =
  live = readFlash ses table sector;
  _ = (if live != old and live != bench then fail "Unexpected partition table. Verify the board and full backup before restoring." else Unit);
  _ = assertReadback ses [(0, C.sliceB 0 table backup), (65536, C.sliceB 65536 4194304 backup)];
  before = outsideTest ses backup;
  _ = (if live != old then program ses table old else Unit);
  # The test allocation was completely erased before staging.
  _ = espMust ses ["erase_region", C.hex0x slot, C.hex0x (testEnd - slot)];
  _ = assertReadback ses [(slot, C.sliceB slot (testEnd - slot) backup)];
  _ = outsideUnchanged ses before;
  print "Verified original partition table, erased bench space and factory boot selection.".

bootGo marker deadline output s =
  if Bytes.contains marker output or C.nowUs Unit >= deadline then (output, s) else
  (r, s2) = Serial.read 512 200 s;
  case r of
    Ok more -> bootGo marker deadline (Bytes.concat [output, more]) s2
  | Err why -> _ = Serial.close s2; fail "serial port: {why}".
verifyFactoryBoot port tool =
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> fail "{port}: {why}");
  _ = print "Hard resetting via RTS pin...";
  s2 = (case C.lines tool port C.hardResetSteps of Ok u -> s | Err why -> _ = Serial.close s; fail why);
  marker = C.bytesOf "Loaded app from partition at offset 0x10000";
  (output, s3) = bootGo marker (C.nowUs Unit + 10000000) (Bytes.empty Unit) s2;
  _ = Serial.close s3;
  if not (Bytes.contains marker output) then fail "Original flash restored, but no factory boot marker appeared on UART"
  else print "UART confirmed the original factory app loaded at 0x10000.".

# the value after "LABEL: " on the first line that starts with it
field label out = case List.filter (String.startsWith "{label}: ") (String.lines out) of
    line :: rest -> String.trim (String.slice line (String.len label + 2) (String.len line))
  | [] -> "".

operate command port mac backup old bench app previous =
  tool = (if command == "restore" then C.linesTool (C.findRoot Unit) else []);
  ses = { port = port, tmp = tempDir "p4-bench" };
  # Connect through a reset into the ROM loader and stay there.
  argv = C.esptoolArgv port "default_reset" "no_reset" ["--no-stub", "get_security_info"];
  (code, out) = (case Proc.runNow (ProcessSpec argv "" [] "" 0) of
      Ok (ProcessResult c o e) -> _ = print (chomp (o + e)); (c, o + e)
    | Err why -> fail "esptool did not run ({strJoin " " argv}): {why}");
  _ = (if code != 0 then fail "esptool exited {code}: get_security_info" else Unit);
  lines = String.lines out;
  _ = (if String.replace ":" "" (field "MAC" out) != String.lower mac or not (List.has "Secure Boot: Disabled" lines)
         or not (List.has "Flash Encryption: Disabled" lines) then
         fail "Expected the original P4 with secure boot and flash encryption off" else Unit);
  device = field "Device" (espMust ses ["flash_id"]);
  _ = (if String.len device != 4 or String.slice device 2 4 != "19" then fail "Expected 32 MiB flash" else Unit);
  if command == "install" then install ses backup old bench app
  else if command == "replace" then replaceApp ses backup bench previous app
  else _ = restore ses backup old bench; verifyFactoryBoot port tool.
  # After install, the flash checker opens the console before it resets.

# ---- command line ---------------------------------------------------------------------
commands = ["plan", "install", "replace", "restore"].
usage = "usage: flash_bench.sol [-h] [--port PORT] [--mac MAC] [--image IMAGE] [--previous PREVIOUS] \{plan,install,replace,restore} backup sha256".
help = "{usage}\n\nStage or undo the P4 flash bench layout using a verified full-device backup.\n\npositional arguments:\n  \{plan,install,replace,restore}\n  backup\n  sha256\n\noptions:\n  -h, --help            show this help message and exit\n  --port PORT\n  --mac MAC             12 hex digits from the originally backed-up P4\n  --image IMAGE\n  --previous PREVIOUS   previous test-slot image for replace".
usageError message = C.usageFail usage "flash_bench.sol" message.
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "port" "" CLI.One, CLI.Option "mac" "" CLI.One,
  CLI.Option "image" "" CLI.One, CLI.Option "previous" "" CLI.One].

main2 parsed command backupPath digestPath =
  backup = backupImage backupPath digestPath;
  (old, bench) = tableSector backup;
  imagePath = CLI.valueOr "" "image" parsed;
  app = (if imagePath == "" then Bytes.empty Unit else checkedApp imagePath);
  if command == "plan" then
    _ = print "Verified backup, original table, and erased test allocation.";
    _ = print "OTA slot {C.hex0x slot}, selector {C.hex0x selector}, journal {C.hex0x journal}, scratch {C.hex0x scratch}.";
    (if imagePath != "" then print "Verified {Bytes.len app}-byte P4 flash image." else Unit)
  else
  port = CLI.valueOr "" "port" parsed;
  mac = CLI.valueOr "" "mac" parsed;
  _ = (if port == "" or mac == "" or ((command == "install" or command == "replace") and imagePath == "") then
         usageError "Flash operations require --port and --mac. Install and replace also require --image." else Unit);
  previousPath = CLI.valueOr "" "previous" parsed;
  previous = (if previousPath == "" then Bytes.empty Unit else readFileBytes previousPath);
  _ = (if command == "replace" and (Bytes.len previous == 0 or Bytes.len previous > slotSize) then
         usageError "replace requires the previous test-slot image" else Unit);
  operate command port mac backup old bench app previous.

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [command, backupPath, digestPath] ->
        if not (List.has command commands) then usageError "argument command: invalid choice: '{command}' (choose from 'plan', 'install', 'replace', 'restore')"
        else main2 parsed command backupPath digestPath
    | [] -> usageError "the following arguments are required: command, backup, sha256"
    | [a] -> usageError "the following arguments are required: backup, sha256"
    | [a, b] -> usageError "the following arguments are required: sha256"
    | more -> usageError "unrecognized arguments: {strJoin " " (List.drop 3 more)}".

>! entry Unit.
