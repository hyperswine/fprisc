# Generate C3 FTM constants referenced by the pinned Wi-Fi archive.
#
#   fpr sol generate_ftm.sol ESP_HAL_CHECKOUT > wifi_ftm.c
A = use "audit".

valuesBlock text i = A.expectText "#[cfg(esp32c3)]" text i |>? (fn j ->
  A.expectText "mod values \{" text (A.runEnd A.isBlank text j) |>? (fn b -> A.upTo "\n}" text b)).
constant block i = A.expectText "pub const " block i |>? (fn j -> A.wordFrom block j |>? (fn w -> (name, k) = w;
  A.expectText ": u16 = " block k |>? (fn k2 -> A.digitsFrom block k2 |>? (fn d -> (number, k3) = d;
  A.expectText ";" block k3 |>? (fn k4 -> Ok ((name, number), k4)))))).
binding text i = A.expectText "est_PHY_" text i |>? (fn j -> A.wordFrom text j |>? (fn w -> (rest, k) = w;
  A.expectText " = values::" text k |>? (fn k2 -> A.wordFrom text k2 |>? (fn v -> (key, k3) = v;
  A.expectText ";" text k3 |>? (fn k4 -> Ok ((String.cat "est_PHY_" rest, key), k4)))))).

# the C source, without its final newline
ftm reference =
  text = readPath (A.joinPath reference "esp-radio/src/wifi/ftm_calibration.rs");
  block = unwrap (A.search A.anyPlace "#[cfg(esp32c3)]" (valuesBlock text) text);
  values = A.dictOf (A.findAll A.anyPlace "pub const " (constant block) block);
  symbols = A.dictOf (A.findAll A.afterNonWord "est_PHY_" (binding text) text);
  String.join "\n" ("#include <stdint.h>" :: List.map (fn kv -> (symbol, key) = kv; "const uint16_t {symbol} = {A.lookup key values};") symbols).

entry u = case args Unit of
    reference :: rest -> print (ftm reference)
  | [] -> A.die 2 "usage: generate_ftm.sol ESP_HAL_CHECKOUT".

>! entry Unit.
