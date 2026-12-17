# Extract C3 PHY bytes and C config layout from the pinned reference trees.
#
#   fpr sol generate_bt.sol ESP_WIFI_SYS_CHECKOUT ESP_HAL_CHECKOUT > ble_config.h
#
# Also writes ble_rom.ld (the C3 ROM linker scripts) in the current directory.
# build.sol calls `generate` directly.
A = use "audit".

types = [("u8","uint8_t"),("u16","uint16_t"),("u32","uint32_t"),("bool","bool"),("*mut esp_bt_hci_tl_t","void *")].

# ---- numbers -------------------------------------------------------------------------
hexDigit d = String.sub "0123456789abcdef" d 1.
hexGo : (fuel : Int | measure fuel) -> Int -> String -> String .
hexGo fuel n acc | fuel <= 0 = acc.
hexGo fuel n acc = if n == 0 and acc != "" then acc else hexGo (fuel - 1) (n / 16) (hexDigit (n % 16) + acc).
# Python's hex(n) for n >= 0, and f"0x{n:02x}"
hexOf n = "0x" + hexGo 64 n "".
hex2 n = digits = hexGo 64 n ""; if String.len digits < 2 then "0x0" + digits else "0x" + digits.
digitValue c = if c >= 48 and c <= 57 then c - 48 else if c >= 97 and c <= 102 then c - 87 else if c >= 65 and c <= 70 then c - 55 else 99.
digitsIn base text = String.codes text |> List.fold (fn acc c -> case acc of
    Err e -> Err e
  | Ok n -> d = digitValue c; if d < base then Ok (n * base + d) else Err "digit") (Ok 0).
# Python's int(text, 0) for the unsigned spellings: 0x, 0o, 0b or decimal, with underscores
intAuto text =
  t = String.trim text;
  lower = String.lower t;
  body = String.replace "_" "" t;
  bad = Err "invalid literal for int() with base 0: '{text}'";
  prefixed base = if String.len body > 2 and not (String.startsWith "_" (String.slice t 2 (String.len t))) then digitsIn base (String.slice body 2 (String.len body)) else bad;
  r = (if t == "" or String.startsWith "_" t or String.endsWith "_" t or String.contains "__" t then bad
       else if String.startsWith "0x" lower then prefixed 16
       else if String.startsWith "0o" lower then prefixed 8
       else if String.startsWith "0b" lower then prefixed 2
       else if String.startsWith "0" body and List.any (fn c -> c != 48) (String.codes body) then bad
       else digitsIn 10 body);
  case r of Ok n -> Ok n | Err e -> bad.

# ---- the controller configuration layout ----------------------------------------------
layoutBody b i = A.expectText "pub struct esp_bt_controller_config_t \{" b i |>? (fn j -> A.upTo "\n}" b j).
# ^    pub (\w+): ([^,]+),
field layout i = A.expectText "    pub " layout i |>? (fn j -> A.wordFrom layout j |>? (fn w -> (name, k) = w;
  A.expectText ": " layout k |>? (fn k2 -> c = strIndexFrom "," layout k2;
  if c > k2 then Ok ((name, String.slice layout k2 c), c + 1) else Err "type"))).

# ---- PHY initialization data ---------------------------------------------------------
maxPower phy i = A.expectText "CONFIG_ESP32_PHY_MAX_TX_POWER: u8 = " phy i |>? (fn j -> A.digitsFrom phy j).
params phy i = A.expectText "params: [" phy i |>? (fn j -> A.upTo "\n    ]" phy j).
# the text without // comments (each up to its newline)
dropComments s = lines = String.split 10 s;
  String.join "\n" (List.map (fn line -> c = String.indexOf "//" line; if c < 0 then line else String.slice line 0 c) lines).
# (0|0x\w+) at i followed by `next`
bound s next i = if A.textAt "0{next}" s i then Ok ("0", i + 1 + String.len next)
  else A.expectText "0x" s i |>? (fn j -> A.wordFrom s j |>? (fn w -> (digits, k) = w;
       A.expectText next s k |>? (fn k2 -> Ok ("0x" + digits, k2)))).
limitPrefix = "limit(CONFIG_ESP32_PHY_MAX_TX_POWER * 4, ".
limitCall s i = A.expectText limitPrefix s i |>? (fn j -> bound s ", " j |>? (fn lo -> (low, k) = lo;
  bound s ")" k |>? (fn hi -> (high, stop) = hi; Ok ((i, stop, low, high), stop)))).
# re.sub of each limit(...) call by hex(min(max(power * 4, low), high))
replaceLimits power data =
  calls = A.findAll A.anyPlace limitPrefix (limitCall data) data;
  (out, last) = List.fold (fn acc call -> (parts, from) = acc; (start, stop, lowText, highText) = call;
      low = unwrap (intAuto lowText); high = unwrap (intAuto highText);
      p4 = power * 4;
      v = (if p4 < low then low else p4);
      (List.append parts [String.slice data from start, hexOf (if v > high then high else v)], stop)) ([], 0) calls;
  String.join "" (List.append out [String.slice data last (String.len data)]).
chunk16 xs = List.map (fn i -> List.take 16 (List.drop (i * 16) xs)) (List.range 0 ((List.len xs - 1) / 16)).

# (the ble_rom.ld text, the header without its final newline)
generate radio package reference =
  lock = A.verifyPackage radio package;
  scripts = A.romScripts reference (A.lockText "esp_radio_reference" lock);
  rom = String.join "" (List.map (fn script -> "INCLUDE \"{A.absolute script}\"\n") scripts);
  bindings = readPath (A.joinPath package "esp-wifi-sys-esp32c3/src/include.rs");
  layout = unwrap (A.search A.anyPlace "pub struct esp_bt_controller_config_t \{" (layoutBody bindings) bindings);
  fields = A.findAll A.lineStart "    pub " (field layout) layout;
  phy = readPath (A.joinPath reference "esp-phy/src/phy_init_data/phy_init_data_esp32c3.rs");
  power = parseInt (unwrap (A.search A.anyPlace "CONFIG_ESP32_PHY_MAX_TX_POWER: u8 = " (maxPower phy) phy));
  data = replaceLimits power (dropComments (unwrap (A.search A.anyPlace "params: [" (params phy) phy)));
  values = List.map (fn x -> unwrap (intAuto x)) (List.filter (fn x -> String.trim x != "") (String.split 44 data));
  _ = (if List.len values != 128 then error "Expected 128 PHY initialization bytes, got {List.len values}" else Unit);
  header = List.concat [
    ["#include <stdbool.h>\n#include <stdint.h>\nstruct c3_btdm_config \{"],
    List.map (fn f -> (name, ty) = f; "    {A.lookup ty types} {name};") fields,
    ["};", "#ifdef C3_PHY_INIT_DATA_IMPLEMENTATION", "const uint8_t c3_phy_init_data[128] __attribute__((aligned(4))) = \{"],
    List.map (fn row -> "    " + String.join ", " (List.map hex2 row) + ",") (chunk16 values),
    ["};", "#endif"]];
  (rom, String.join "\n" header).

entry : unsafe Unit -> Unit .
entry u = case args Unit of
    [package, reference] -> (rom, header) = generate (A.radioDir (A.findRoot Unit)) package reference;
      _ = writeNow "ble_rom.ld" rom;
      print header
  | _ -> A.die 2 "usage: generate_bt.sol ESP_WIFI_SYS_CHECKOUT ESP_HAL_CHECKOUT".

>! entry Unit.
