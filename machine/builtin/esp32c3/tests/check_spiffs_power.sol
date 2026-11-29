# check_spiffs_power.sol: build and run spiffs_power.c against IDF's SPIFFS,
# using the generated settings from a file-enabled IDF 5.3.2 C3 build. The
# Sol port of check_spiffs_power.sh (29 November 2026):
#
#   fpr sol tests/check_spiffs_power.sol PATH/TO/BUILD [ARGS...]
#
# IDF_PATH names ESP-IDF; CC the C compiler (default cc). The check's own
# exit status is this script's. This directory is found from the command
# line; FPR_C3_BOARD (the board directory) overrides it.
unsafe program.
CB = use "../check_board".
L = use "std/list".
Ord = use "std/order".

check config rest =
  _ = (case Try.statKind "{config}/config/sdkconfig.h" of Ok KFile -> Unit | _ -> CB.die 1 "missing {config}/config/sdkconfig.h");
  idf = (case Env.get "IDF_PATH" of Ok (EnvText v) -> v | _ -> CB.die 1 "IDF_PATH: parameter not set");
  src = "{idf}/components/spiffs";
  here = (case Env.get "FPR_C3_BOARD" of
      Ok (EnvText d) -> (if d != "" then "{d}/tests" else CB.scriptDir "check_spiffs_power.sol")
    | _ -> CB.scriptDir "check_spiffs_power.sol");
  tmp = tempDir "spiffs-power";
  _ = unwrap (CB.createFileNow "{tmp}/esp_log.h" (Bytes.empty Unit));
  _ = unwrap (CB.createFileNow "{tmp}/esp_assert.h" (CB.bytesOf "#define ESP_STATIC_ASSERT _Static_assert\n"));
  sources = (case Try.ls "{src}/spiffs/src" of
      Ok names -> List.map (fn n -> "{src}/spiffs/src/{n}") (L.sortWith Ord.string (List.filter (Str.endsWith ".c") names))
    | Err e -> CB.die 1 "{src}/spiffs/src: {str e}");
  cc = (case Env.get "CC" of Ok (EnvText v) -> (if v == "" then "cc" else v) | _ -> "cc");
  argv = List.concat [[cc, "-std=c11", "-O2", "-I{tmp}", "-I{config}/config", "-I{src}/include", "-I{src}/spiffs/src",
    "{here}/spiffs_power.c"], sources, ["-lz", "-o", "{tmp}/check"]];
  _ = (case Proc.inheritNow (ProcessSpec argv "" [] "" 0) of
      Ok 0 -> Unit
    | Ok code -> CB.die code "{cc} exited {code}"
    | Err why -> CB.die 1 "{cc}: {why}");
  case Proc.inheritNow (ProcessSpec ("{tmp}/check" :: rest) "" [] "" 0) of
    Ok code -> Script.exit code
  | Err why -> CB.die 1 "{tmp}/check: {why}".

>! case args Unit of
    config :: rest -> check config rest
  | [] -> CB.die 2 "usage: fpr sol tests/check_spiffs_power.sol PATH/TO/BUILD [ARGS...]".
