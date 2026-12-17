# build_app.sol: build an external FP-RISC Builtin program using the active
# ESP-IDF environment. The Sol port of build_app.py (29 November 2026). From
# the application's directory, with `board` the absolute path to this board
# directory:
#
#   fpr sol "$board/build_app.sol" SOURCE [--build-dir DIR] [--flash]
#       [--files PARTITION] [--journal] [--stats]
#
# It runs ESP-IDF's $IDF_PATH/tools/idf.py (as the Python ran it under its
# own interpreter) and prints the application image path. The board directory
# is found from the command line; FPR_C3_BOARD overrides it.
# Exit status: 0 built, 1 build failure, 2 usage.
unsafe program.
CB = use "./check_board".
CLI = use "../../../sol/lib/cli".

usage = "usage: fpr sol build_app.sol [-h] [--build-dir BUILD_DIR] [--flash] [--files PARTITION] [--journal] [--stats] source".
help = usage + "\n\nBuild an external FP-RISC Builtin program using the active ESP-IDF environment.\n\n" +
  "positional arguments:\n  source\n\noptions:\n  -h, --help            show this help message and exit\n" +
  "  --build-dir BUILD_DIR\n                        override the per-app build directory\n" +
  "  --flash               build an OTA-slot application image\n" +
  "  --files PARTITION     enable SPIFFS on this partition label\n" +
  "  --journal             use the dedicated append-only partition\n" +
  "  --stats               enable runtime measurement primitives".
bad message = CB.usageError usage "build_app.sol" message.

specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "build-dir" "" CLI.One, CLI.Option "flash" "" CLI.Switch,
         CLI.Option "files" "" CLI.One, CLI.Option "journal" "" CLI.Switch, CLI.Option "stats" "" CLI.Switch].

# [A-Za-z0-9_.-]{1,16}
labelOk t = String.len t >= 1 and String.len t <= 16 and List.all (fn c ->
  (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 46 or c == 45) (String.codes t).

lastSlash t = List.fold (fn acc i -> if String.at t i == 47 then i else acc) (0 - 1) (CB.upto (String.len t)).
parentOf t = i = lastSlash t; if i < 0 then "." else if i == 0 then "/" else String.slice t 0 i.
nameOf t = String.slice t (lastSlash t + 1) (String.len t).
# Path.stem: the name without its last suffix (a leading dot is not one)
stemOf t =
  n = nameOf t;
  dot = List.fold (fn acc i -> if String.at n i == 46 then i else acc) (0 - 1) (CB.upto (String.len n));
  if dot <= 0 then n else String.slice n 0 dot.

# an absolute path with "." and ".." resolved lexically
normalize path =
  parts = List.fold (fn acc part -> if part == "" or part == "." then acc
    else if part == ".." then (case acc of [] -> [] | p :: ps -> ps) else part :: acc) [] (String.split 47 path);
  "/" + strJoin "/" (List.rev parts).
absolute cwd path = normalize (if String.startsWith "/" path then path else "{cwd}/{path}").
# Path.resolve(): symlinks followed, the last one too, where the path exists
resolve cwd path =
  abs = absolute cwd path;
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["sh","-c","realpath \"$1\" 2>/dev/null || \{ cd \"$(dirname \"$1\")\" 2>/dev/null && printf '%s/%s' \"$(pwd -P)\" \"$(basename \"$1\")\"; }","resolve",abs] "" [] "" 0));
  if code == 0 and String.trim out != "" then normalize (String.trim out) else abs.

onOff b = if b then "ON" else "OFF".

main argv =
  parsed = (case CLI.parse specs argv of Ok p -> p | Err why -> bad why);
  _ = (if CLI.flag "help" parsed then CB.helpExit help else Unit);
  sourceArg = (case CLI.operands parsed of [s] -> s | [] -> bad "the following arguments are required: source" | more -> bad "unrecognized arguments: {strJoin " " (List.drop 1 more)}");
  flash = CLI.flag "flash" parsed;
  journal = CLI.flag "journal" parsed;
  stats = CLI.flag "stats" parsed;
  files = CLI.values "files" parsed;
  buildDir = CLI.valueOr "" "build-dir" parsed;
  ProcessResult c0 cwdOut e0 = unwrap (Proc.runNow (ProcessSpec ["pwd","-P"] "" [] "" 0));
  cwd = String.trim cwdOut;
  source = resolve cwd sourceArg;
  _ = (case Try.statKind source of Ok KFile -> Unit | _ -> bad "missing FP-RISC source {source}");
  _ = (case files of [label] -> (if labelOk label then Unit else bad "use a SPIFFS partition label of 1 to 16 letters, digits, dots, underscores or hyphens") | _ -> Unit);
  idf = (case Env.get "IDF_PATH" of Ok (EnvText v) -> v | _ -> "");
  _ = (if idf == "" then bad "activate the ESP-IDF environment first" else Unit);
  board = CB.scriptDir "build_app.sol";
  mode = if flash then "flash" else "ram";
  label = (case files of [l] -> l | _ -> "");
  configuration = (if label != "" then "{mode}-{label}" else mode) + (if journal then "-journal" else "") + (if stats then "-stats" else "");
  build = resolve cwd (if buildDir != "" then buildDir else "{parentOf source}/build/{stemOf source}/{configuration}");
  argv2 = ["{idf}/tools/idf.py", "-C", board, "-B", build,
    "-DSDKCONFIG={build}/sdkconfig", "-DFPR_PROGRAM={source}",
    "-DFPR_RAW_JOURNAL={onOff journal}", "-DFPR_RUNTIME_STATS={onOff stats}",
    "-DFPR_FLASH_BOOT={onOff flash}", "-DFPR_FLASH_FILES={onOff (label != "")}",
    "-DFPR_FLASH_LABEL={if label != "" then label else "fprfiles"}", "build"];
  _ = (case Proc.streamNow (ProcessSpec argv2 "" [] "" 0) of
      Ok 0 -> Unit
    | Ok code -> CB.die 1 "idf.py exited {code}"
    | Err why -> CB.die 1 "idf.py did not run: {why}");
  print "{build}/c3_builtin.bin".

>! main (args Unit).
