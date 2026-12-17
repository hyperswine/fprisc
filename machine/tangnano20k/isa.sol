B = use "../../sol/lib/build".
CLI = use "../../sol/lib/cli".
digits word = word != "" and List.all (fn c -> c >= 48 and c <= 57) (String.codes word).
extension name token =
  if not (String.startsWith name token) then False else
    version = String.slice token (String.len name) (String.len token);
    case String.split 112 version of [a,b] -> version == a + "p" + b and digits a and digits b | _ -> False.
value line = String.trim (String.slice line (String.find 58 line + 1) (String.len line)).
field label lines = case List.filter (String.startsWith label) lines of
    line :: _ -> value line | [] -> error "missing {label} in ELF attributes".
verify report xlen compressed =
  _ = (if List.has xlen ["32","64"] then Unit else error "board XLEN must be 32 or 64");
  _ = (if String.contains "ELF{xlen}" report and String.contains "little endian" report then Unit else error "board requires a little-endian ELF{xlen} image");
  lines = List.map String.trim (String.lines report);
  flags = (String.split 44 (field "Flags:" lines)) ! 0;
  bits = String.slice flags 2 (String.len flags);
  valid = String.startsWith "0x" flags and bits != "" and List.all (fn c -> c == 48) (String.codes (String.slice bits 0 (String.len bits - 1)));
  _ = (if valid and (String.endsWith "0" bits or (compressed and String.endsWith "1" bits)) then Unit
    else error "board requires a soft-float ABI and explicitly selected compressed instructions");
  arch = field "Tag_RISCV_arch:" lines;
  _ = (if String.startsWith "\"" arch and String.endsWith "\"" arch then Unit else error "invalid ELF architecture attribute");
  text = String.sub arch 1 (String.len arch - 2);
  items = String.split 95 text;
  allowed = List.append ["rv{xlen}i","m","zicsr","zifencei","zmmul"] (if compressed then ["c"] else []);
  _ = List.map (fn item -> if List.any (fn name -> extension name item) allowed then Unit else error "unsupported board ISA extension: {item}") items;
  if items != [] and String.join "_" items == text and extension "rv{xlen}i" (items ! 0) and List.any (extension "m") items then Unit
  else error "board image must declare RV{xlen}IM".
check image xlen compressed = verify (B.query ["riscv64-unknown-elf-readelf","-Ah",image]) xlen compressed.
>! parsed = unwrap (CLI.parse [CLI.Option "xlen" "" CLI.One,CLI.Option "compressed" "" CLI.Switch,CLI.Option "report" "" CLI.Switch] (args Unit));
  xlen = CLI.valueOr "64" "xlen" parsed;
  compressed = CLI.flag "compressed" parsed;
  case CLI.operands parsed of [path] ->
    _ = (if CLI.flag "report" parsed then verify (readPath path) xlen compressed else check path xlen compressed);
    print "PASS: linked ELF uses the selected RV{xlen}IM/IMC soft-float ABI; no A/F/D libraries"
  | _ -> error "expected IMAGE [--xlen 32|64] [--compressed]".
