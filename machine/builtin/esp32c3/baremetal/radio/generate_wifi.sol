# Translate the pinned C3 Wi-Fi bindgen ABI into C declarations.
#
#   fpr sol generate_wifi.sol ESP_WIFI_SYS_CHECKOUT > wifi_config.h
#
# check_wifi_layout, build.sol and tests/check-tasks.sol `use` this file
# (bindings, fields, header, structs).
A = use "audit".
CLI = use "../../../../../sol/lib/cli".
M = use "std/sortedmap".

structs = ["wifi_osi_funcs_t","wpa_crypto_funcs_t","wifi_init_config_t",
  "wifi_active_scan_time_t","wifi_scan_time_t","wifi_scan_channel_bitmap_t",
  "wifi_scan_config_t","wifi_country_t","wifi_pmf_config_t",
  "wifi_scan_threshold_t","wifi_bss_max_idle_config_t","wifi_ap_config_t",
  "wifi_sta_config_t","wifi_nan_sync_config_t","wifi_config_t",
  "coex_adapter_funcs_t","wifi_he_ap_info_t","wifi_ap_record_t"].
constants = ["ESP_WIFI_OS_ADAPTER_VERSION","ESP_WIFI_OS_ADAPTER_MAGIC",
  "WIFI_INIT_CONFIG_MAGIC","COEX_ADAPTER_VERSION","COEX_ADAPTER_MAGIC"].
optionPrefix = "::core::option::Option<".
functionPrefix = "unsafe extern \"C\" fn(".
primitives = List.concat [[("()","void"),("bool","bool"),("usize","size_t"),("isize","ptrdiff_t")],
  List.map (fn w -> ("u{w}", "uint{w}_t")) [8,16,32,64],
  List.map (fn w -> ("i{w}", "int{w}_t")) [8,16,32,64]].
cTypes = [("c_void","void"),("c_char","char"),("c_int","int"),("c_uint","unsigned int"),
  ("c_uchar","unsigned char"),("c_schar","signed char"),
  ("c_short","short"),("c_ushort","unsigned short"),
  ("c_long","long"),("c_ulong","unsigned long"),
  ("c_longlong","long long"),("c_ulonglong","unsigned long long")].

# ---- Python's str methods --------------------------------------------------------------
backGo : (Int -> Bool) -> String -> (fuel : Int | measure fuel) -> Int -> Int .
backGo p s fuel j | fuel <= 0 = j.
backGo p s fuel j = if j > 0 and p (String.at s (j - 1)) then backGo p s (fuel - 1) (j - 1) else j.
rstripBy p s = String.slice s 0 (backGo p s (String.len s + 1) (String.len s)).
lstripBy p s = String.slice s (A.runEnd p s 0) (String.len s).
strip s = rstripBy A.isBlank (lstripBy A.isBlank s).
cleanValue s = strip (rstripBy (fn c -> c == 44) (strip s)).
dropPrefix p s = if String.startsWith p s then String.slice s (String.len p) (String.len s) else s.

# Split a Rust parameter list outside nested callback types.
argStep text n acc i = (depth, start, out) = acc; c = String.at text i;
  previous = (if i == 0 then String.at text (n - 1) else String.at text (i - 1));
  if c == 40 or c == 60 or c == 91 then (depth + 1, start, out)
  else if c == 41 or c == 93 or (c == 62 and previous != 45) then (depth - 1, start, out)
  else if c == 44 and depth == 0 then (depth, i + 1, List.append out [strip (String.slice text start i)])
  else acc.
arguments text = n = String.len text;
  (d, start, out) = (if n == 0 then (0, 0, []) else List.fold (argStep text n) (0, 0, []) (List.range 0 (n - 1)));
  rest = strip (String.slice text start n);
  if rest != "" then List.append out [rest] else out.

# ---- the bindings ---------------------------------------------------------------------
# pub, closers: the offsets of the lines that start with "pub " (where every pattern
# below is anchored) and with "}"
Bindings = Record { source : String, pub : List Int, closers : List Int, aliases : M.SortedMap String String }.
# ^pub type (\w+)\s*=\s*(.*?);
aliasAt s i = A.expectText "pub type " s i |>? (fn j -> A.wordFrom s j |>? (fn w -> (name, k) = w;
  A.expectText "=" s (A.runEnd A.isBlank s k) |>? (fn k2 -> A.upTo ";" s (A.runEnd A.isBlank s k2) |>? (fn v -> (value, stop) = v;
  Ok ((name, value), stop))))).
# re.findall over the candidate lines: a match hides the candidates inside it
findAt m offsets = (found, end) = List.fold (fn acc i -> (out, after) = acc;
    if i < after then acc else case m i of Ok (x, stop) -> (x :: out, stop) | Err e -> acc) ([], 0) offsets;
  List.rev found.
firstAt m offsets = case findAt m offsets of x :: rest -> Ok x | [] -> Err "no match".
# (dict: the last definition of a name wins)
bindings source = pub = A.linesStarting "pub " source;
  aliases = findAt (aliasAt source) (List.filter (fn i -> A.textAt "pub type " source i) pub);
  { source = source, pub = pub, closers = A.linesStarting "}" source, aliases = List.fold (fn m kv -> (k, v) = kv; M.insert k v m) M.strings aliases }.

# ^pub (struct|union) NAME \{(.*?)^\}: (kind, body, position)
declAt b kind name i = A.expectText "pub {kind} {name} \{" b.source i |>? (fn j ->
  case List.filter (fn c -> c > j) b.closers of
      [] -> Err "unterminated"
    | close :: rest -> Ok ((kind, String.slice b.source j close, i), close + 1)).
declaration b name =
  candidates = List.filter (fn i -> A.textAt "pub struct {name} \{" b.source i or A.textAt "pub union {name} \{" b.source i) b.pub;
  kindAt i = if A.textAt "pub struct " b.source i then "struct" else "union";
  case firstAt (fn i -> declAt b (kindAt i) name i) candidates of Ok d -> d | Err e -> error "no declaration of {name}".
kindOf b name = (kind, body, p) = declaration b name; kind.
# re.sub(r"^    #\[.*?\]$", "", body, flags=re.M)
dropAttributes body = String.join "\n" (List.map (fn line ->
  if String.startsWith "    #[" line and String.len line >= 7 and String.endsWith "]" line then "" else line) (String.split 10 body)).
# ^    pub (\w+):\s*  -> (name, header start, value start)
headerAt s i = A.expectText "    pub " s i |>? (fn j -> A.wordFrom s j |>? (fn w -> (name, k) = w;
  A.expectText ":" s k |>? (fn k2 -> stop = A.runEnd A.isBlank s k2; Ok ((name, i, stop), stop)))).
# The (field, Rust type) pairs of a struct or union, as re.split by field headers.
fields b struct =
  (kind, raw, p) = declaration b struct;
  body = dropAttributes raw;
  headers = findAt (headerAt body) (A.linesStarting "    pub " body);
  ends = List.append (List.drop 1 (List.map (fn h -> (name, i, stop) = h; i) headers)) [String.len body];
  first = (case headers of [] -> String.len body | h :: rest -> (name, i, stop) = h; i);
  _ = (if strip (String.slice body 0 first) != "" then error "Unexpected {struct} field layout" else Unit);
  List.map (fn pair -> (h, e) = pair; (name, i, stop) = h; (name, cleanValue (String.slice body stop e))) (List.zip headers ends).

# the index of the parenthesis closing a callback's parameter list, or -1
parenStep body acc i = (count, close) = acc; c = String.at body i;
  next = count + (if c == 40 then 1 else 0) - (if c == 41 then 1 else 0);
  if count == 0 then acc else (next, i).
closeParen body = n = String.len body;
  (count, close) = List.fold (parenStep body) (1, 0) (if n == 0 then [] else List.range 0 (n - 1));
  if count != 0 then 0 - 1 else close.
# ^\*(mut|const) (.*)$ : (const qualifier, pointee)
pointer ty = rest = (if String.startsWith "*mut " ty then Ok ("", String.slice ty 5 (String.len ty))
    else if String.startsWith "*const " ty then Ok ("const ", String.slice ty 7 (String.len ty)) else Err "not a pointer");
  case rest of
      Err e -> Err e
    | Ok (q, p) -> nl = String.indexOf "\n" p;
        if nl < 0 then Ok (q, p) else if nl == String.len p - 1 then Ok (q, String.slice p 0 nl) else Err "multiline".
# __BindgenBitfieldUnit<(.+)>
bitfield ty = if String.startsWith "__BindgenBitfieldUnit<" ty and String.endsWith ">" ty then
    inner = String.slice ty 22 (String.len ty - 1);
    if inner != "" and String.indexOf "\n" inner < 0 then Ok inner else Err "no"
  else Err "no".
# \[([^;]+);\s*(\d+)(?:usize)?\] : (element, length)
array ty = if String.len ty >= 2 and String.startsWith "[" ty and String.endsWith "]" ty then
    inner = String.slice ty 1 (String.len ty - 1);
    semi = String.indexOf ";" inner;
    if semi <= 0 then Err "no" else
      at = A.runEnd A.isBlank inner (semi + 1);
      stop = A.runEnd A.isDigit inner at;
      tail = String.slice inner stop (String.len inner);
      if stop > at and (tail == "" or tail == "usize") then Ok (String.slice inner 0 semi, String.slice inner at stop) else Err "no"
  else Err "no".

cType : unsafe Bindings -> String -> String -> String -> String .
cType b ty0 name qualification =
  ty = (if String.startsWith optionPrefix ty0 then cleanValue (String.slice ty0 (String.len optionPrefix) (String.len ty0 - 1)) else ty0);
  if String.startsWith functionPrefix ty then
    body = String.slice ty (String.len functionPrefix) (String.len ty);
    close = closeParen body;
    _ = (if close < 0 then error "Unbalanced callback declaration: {ty}" else Unit);
    after = strip (String.slice body (close + 1) (String.len body));
    result = (if after != "" then strip (dropPrefix "->" after) else "()");
    params = List.map (fn arg -> if arg == "..." then "..." else
        cType b (afterColon arg) "" "")
      (arguments (String.slice body 0 close));
    joined = String.join ", " params;
    cType b result "(*{qualification}{name})({if joined == "" then "void" else joined})" ""
  else case pointer ty of
      Ok (const, pointee) -> cType b pointee "*{qualification}{name}" const
    | Err e -> case bitfield ty of
        Ok inner -> cType b inner name qualification
      | Err e2 -> case array ty of
          Ok (element, length) -> cType b element "{name}[{length}]" qualification
        | Err e3 -> if M.member ty b.aliases then cType b (strip (M.getOr "" ty b.aliases)) name qualification
            else
              base = (if List.has ty structs then ty
                      else if String.startsWith "crate::c_types::" ty then A.lookup (lastSegment ty) cTypes
                      else A.lookup ty primitives);
              strip "{qualification}{base} {name}".
afterColon arg = colon = String.indexOf ":" arg;
  if colon < 0 then error "IndexError: {arg}" else strip (String.slice arg (colon + 1) (String.len arg)).
lastSegment ty = parts = String.split 58 ty; List.last parts.

constantAt s name i = A.expectText "pub const {name}: u32 = " s i |>? (fn j -> A.digitsFrom s j |>? (fn d -> (value, k) = d;
  A.expectText ";" s k |>? (fn k2 -> Ok (value, k2)))).

# the header, without its final newline
header : unsafe Bindings -> String .
header b = List.concat [
    ["#pragma once\n#include <stdbool.h>\n#include <stddef.h>\n#include <stdint.h>"],
    List.map (fn name -> "#define {name} UINT32_C({unwrap (firstAt (constantAt b.source name) b.pub)})") constants,
    List.concat (List.map (fn name -> List.concat [
      ["typedef {kindOf b name} \{"],
      List.map (fn f -> (field, ty) = f; "    {cType b ty field ""};") (fields b name),
      ["} {name};"]]) structs)]
  |> String.join "\n".

bindingsOf package = bindings (readPath (A.joinPath package "esp-wifi-sys-esp32c3/src/include.rs")).

# ---- command line -------------------------------------------------------------------
usage = "usage: generate_wifi.sol [-h] package".
help = "{usage}\n\nTranslate the pinned C3 Wi-Fi bindgen ABI into C declarations.\n\npositional arguments:\n  package     locked esp-wifi-sys checkout\n\noptions:\n  -h, --help  show this help message and exit".
usageError message = A.die 2 "{usage}\ngenerate_wifi.sol: error: {message}".

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse [CLI.Option "help" "h" CLI.Switch] (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [package] -> _ = A.verifyPackage (A.radioDir (A.findRoot Unit)) package; print (header (bindingsOf package))
    | [] -> usageError "the following arguments are required: package"
    | more -> usageError "unrecognized arguments: {String.join " " (List.drop 1 more)}".

>! entry Unit.
