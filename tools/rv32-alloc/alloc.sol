# Intent: select compiler-emitted RV32 P1 bumps, preserving the refill path.
# Site offsets refer to the original assembly bytes, including line endings.
B = use "sol/lib/build".
C = use "sol/lib/cli".
J = use "std/jsondoc".
L = use "std/list".
M = use "std/sortedmap".
Ord = use "std/order".
P = use "std/parse".
Project = use "sol/lib/project".

Site = Type (Site Int Int Int String).
loadLine = "    lw t4, 240(t3)".
branch = "    beqz t4, ".
labelChar c = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95.
refillLabel name = String.startsWith ".L" name and String.endsWith "_refill" name and String.len name > 9
  and List.all labelChar (String.codes (String.slice name 2 (String.len name - 7))).
check ok msg = if ok then Unit else error msg.
readText path = unwrap (Utf8.decode (Project.readBytesNow path)).
sources root =
  units = root + ".units";
  paths = root :: (if B.testPath "-f" units then List.filter (fn p -> p != "") (String.lines (readText units)) else []);
  List.map (fn p -> String.replace "\r" "\n" (String.replace "\r\n" "\n" (readText p))) paths.

endOfSite : String -> (lines : List String | measure lines) -> Int -> Int -> String -> (Int, Int).
endOfSite label lines offset count prev = case lines of
    line :: rest ->
      if line == label + ":" then
        bumped = String.slice label 0 (String.len label - 7) + "_bumped";
        _ = check (count >= 20 and String.trim prev == "j {bumped}") "unexpected bump sequence at {label}";
        (offset, 4 * count + 16)
      else if count >= 32 or not (String.startsWith "    " line) then error "unexpected bump sequence at {label}"
      else endOfSite label rest (offset + String.len line + 1) (count + 1) line
  | [] -> error "missing refill label {label}".

scan : (lines : List String | measure lines) -> Int -> List Site -> List Site.
scan lines offset found = case lines of
    [] -> List.rev found
  | line :: rest ->
    next = offset + String.len line + 1;
    case rest of
      load :: jump :: body -> if line == "    mv t3, tp" and load == loadLine and String.startsWith branch jump then
        label = String.slice jump (String.len branch) (String.len jump);
        _ = check (refillLabel label) "unexpected refill label {label}";
        (end,cost) = endOfSite label body (next + String.len load + String.len jump + 2) 3 jump;
        scan body (next + String.len load + String.len jump + 2) (Site offset end cost label :: found)
      else if String.contains loadLine line then error "unrecognized P1 bump site" else scan rest next found
    | _ -> if String.contains loadLine line then error "incomplete P1 bump site" else scan rest next found.

sites src = scan (String.lines src) 0 [].
costOf (Site _ _ cost _) = cost.

# Compare the ratios as exact integers. Source order breaks equal scores.
rank (ia,(ca,ha)) (ib,(cb,hb)) = case Ord.int (hb * ca) (ha * cb) of
    Ord.Equal -> Ord.int ia ib
  | order -> order.
select costs hits budget =
  _ = check (budget >= 0 and List.len costs == List.len hits and List.all (fn h -> h >= 0) hits) "invalid profile or budget";
  indexes = List.zip (List.range 0 (List.len costs - 1)) (List.zip costs hits);
  List.fold (fn state entry ->
    (keep,remaining,usedHits) = state; (i,(cost,n)) = entry;
    if n > 0 and cost <= remaining then (M.insert i True keep, remaining - cost, usedHits + n) else state)
    (M.ints, budget, 0) (L.sortWith rank indexes).

symbols elf key count =
  prefix = "bump_{key}_";
  table = List.fold (fn pcs line -> case String.words line of
      [address,kind,name] -> if (kind == "t" or kind == "T") and String.startsWith prefix name then
        i = unwrap (Try.parseInt (String.slice name (String.len prefix) (String.len name)));
        _ = check (i >= 0 and i < count) "profile ELF does not match input";
        M.insert (unwrap (P.run P.hex address)) i pcs
      else pcs
    | _ -> pcs) M.ints (String.lines (B.query ["riscv64-unknown-elf-nm",elf]));
  _ = check (M.size table > 0) "profile ELF does not match input"; table.

# Trace records are three little-endian words. Reads can end mid-record.
records : M.SortedMap Int Int -> Bytes -> Int -> (remaining : Int | measure remaining) -> M.SortedMap Int Int -> M.SortedMap Int Int.
records pcs bytes offset remaining counts =
  if remaining <= 0 then counts else
    addr = case Bytes.u32le offset bytes of Some n -> n | None -> error "invalid trace record";
    i = M.getOr (-1) addr pcs;
    next = if i < 0 then counts else M.insert i (1 + M.getOr 0 i counts) counts;
    records pcs bytes (offset + 12) (remaining - 1) next.
collect elf trace key count =
  pcs = symbols elf key count;
  reader = unwrap (Stream.openRead trace 786432);
  (result,last) = Stream.foldChunks (fn state chunk ->
    (counts,partial) = state;
    bytes = if Bytes.len partial == 0 then chunk else Bytes.concat [partial,chunk];
    n = Bytes.len bytes / 12; end = 12 * n;
    (records pcs bytes 0 n counts, unwrap (Bytes.slice end (Bytes.len bytes - end) bytes)))
    (M.ints, Bytes.empty Unit) reader;
  _ = unwrap (Stream.closeRead last); (counts,leftover) = unwrap result;
  _ = check (Bytes.len leftover == 0) "truncated trace record";
  List.map (fn i -> M.getOr 0 i counts) (List.range 0 (count - 1)).

writeChunks : Bytes -> (remaining : Int | measure remaining) -> ByteWriter -> ByteWriter.
writeChunks bytes remaining writer =
  if remaining <= 0 then writer else
    n = Numeric.min remaining 65536;
    (done,next) = Stream.writeChunk (unwrap (Bytes.slice (Bytes.len bytes - remaining) n bytes)) writer;
    _ = unwrap done;
    if remaining <= 65536 then next else writeChunks bytes (remaining - 65536) next.
writeText path text =
  bytes = unwrap (Utf8.encode text); writer = unwrap (Stream.openWrite path 65536);
  unwrap (Stream.closeWrite (writeChunks bytes (Bytes.len bytes) writer)).
textSize scratch source =
  obj = "{scratch}/unit.o";
  argv = ["riscv64-unknown-elf-as","-march=rv32imac_zicsr_zifencei","-mabi=ilp32","-o",obj,"-"];
  ProcessResult code _ err = unwrap (Proc.runNow (ProcessSpec argv "" [] source 0));
  _ = check (code == 0) "assembler failed: {err}";
  List.sum (List.map (fn line -> case String.words line of
    name :: size :: _ -> if String.startsWith ".text" name then unwrap (Try.parseInt size) else 0
    | _ -> 0) (String.lines (B.query ["riscv64-unknown-elf-size","-A",obj]))).

render src group first key keep =
  (parts,cold,start,last,changed) = List.fold (fn state site ->
    (parts,cold,start,i,changed) = state; Site lo hi cost label = site;
    gap = String.slice src start lo; hot = M.member i keep;
    body = if hot then String.slice src lo hi else "";
    (body :: "bump_{key}_{i}:\n" :: gap :: parts, gap :: cold, hi, i + 1, changed or hot))
    ([],[],0,first,False) group;
  suffix = String.slice src start (String.len src);
  (String.join "" (List.rev (suffix :: parts)),String.join "" (List.rev (suffix :: cold)),last,changed).

# jsondoc preserves large integer tokens as JReal text. Parse that text as an
# exact integer and reject fractional or exponent counts just like other non-ints.
hitCount value = case value of
    J.JNum n -> n
  | J.JReal digits -> unwrap (Try.parseInt digits)
  | _ -> error "expected an integer hit count".
run root out parsed =
  srcs = sources root; groups = List.map sites srcs;
  costs = List.map costOf (List.concat groups); count = List.len costs;
  _ = check (count > 0) "expected RV32 QOS Native P1 bump sites";
  key = String.slice (Hex.encode (Sha256.bytes (unwrap (Utf8.encode (String.join (String.fromCode 0) srcs))))) 0 24;
  profile = C.valueOr "" "profile" parsed; elf = C.valueOr "" "elf" parsed; trace = C.valueOr "" "trace" parsed;
  budget = unwrap (Try.parseInt (C.valueOr "0" "budget" parsed));
  hits = if profile != "" then
    text = readText profile; size = String.len text;
    doc = unwrap (J.parseWith (J.Limits size 128 size size) text);
    _ = check (unwrap (J.get "key" doc |>? J.text) == key and elf == "" and trace == "") "mismatched or ambiguous profile";
    List.map hitCount (unwrap (J.get "hits" doc |>? J.items))
    else if elf != "" and trace != "" then collect elf trace key count
    else if elf == "" and trace == "" then List.map (fn c -> 0) costs
    else error "provide both --elf and --trace";
  (keep,remaining,usedHits) = select costs hits budget;
  scratch = tempDir "rv32-alloc";
  (reversed,_,growth) = List.fold (fn state unit ->
    (files,first,extra) = state; (src,group) = unit;
    (code,cold,last,changed) = render src group first key keep;
    delta = if changed then textSize scratch code - textSize scratch cold else 0;
    (code :: files,last,extra + delta)) ([],0,0) (List.zip srcs groups);
  _ = check (growth <= budget) "measured text exceeds budget, reduce the budget and retry";
  _ = B.command ["mkdir",out]; dest = B.query ["realpath",out];
  sidecars = List.map (fn item ->
    (i,code) = item; name = if i == 0 then "main.s" else "unit{i}.s";
    _ = writeText "{dest}/{name}" code; "{dest}/{name}\n")
    (List.zip (List.range 0 (List.len reversed - 1)) (List.rev reversed));
  _ = writeText "{dest}/main.s.units" (String.join "" (List.drop 1 sidecars));
  _ = if B.testPath "-f" (root + ".abirev") then B.command ["cp",root + ".abirev","{dest}/main.s.abirev"] else Unit;
  numbers = String.join ", " (List.map str hits);
  _ = writeText "{dest}/profile.json" "\{\"key\": \"{key}\", \"hits\": [{numbers}]\}";
  _ = print "measured extra text={growth}";
  print "kept={M.size keep}/{count} reserved={budget - remaining} hits={usedHits}/{List.sum hits}".

usage = "usage: sol tools/rv32-alloc.sol ROOT.s OUT [--budget BYTES] [--profile FILE | --elf ELF --trace TRACE]".
main argv =
  opts = C.Option "help" "h" C.Switch :: List.map (fn key -> C.Option key "" C.One) ["budget","elf","trace","profile"];
  parsed = unwrap (C.parse opts argv);
  if C.flag "help" parsed then print usage else case C.operands parsed of
    [root,out] -> run root out parsed
  | _ -> error usage.
