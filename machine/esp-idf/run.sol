# run.sol: build an FP-RISC program for the ESP32-P4, flash it and be its
# console. The Sol port of the retired run.sh and console.py (removed by the
# Sol-only cutover, commit 1b4aca16); `fpr run PROG --host=esp-idf` comes here.
# From the repository root:
#
#   ./fpr sol machine/esp-idf/run.sol PROGRAM.fpr [--port DEVICE] [--out DIR]
#       [--timeout SECONDS] [--input LINE]... [--verbose] [--console-only]
#
# A board program then behaves like a posix one under `fpr run`:
# - the board is reset and its boot chatter dropped; from the runtime's first
#   line on, the program's output goes to stdout, and the runtime's own
#   "[fpr] ..." lines and ESP-IDF's error lines to stderr (--verbose passes
#   ESP-IDF's info and warning lines, and the build's output, through too);
# - each --input LINE is typed into the console once the runtime is up (Enter
#   as CR, which the board's stdin turns into "\n"): Sys.readLine reads them;
# - the exit status is the program's: the board prints
#   "[fpr] program ended (status N)" when it ends, and this exits N. A panic
#   ends with status 1 the same way. A board that resets under the program (a
#   crash, a watchdog) exits 2, saying so. A program that never ends (a server)
#   runs until --timeout (or FPR_ESP_TIMEOUT) seconds pass: exit 124, as
#   timeout(1) does. With no timeout it runs until interrupted.
#
# --port, else FPR_ESP_PORT, else the one USB serial device attached (refused
# when there are none or several). --out, else FPR_ESP_OUT, else
# build/esp-idf/<program>. --console-only skips the build and the flash: it
# resets the board with esptool and watches the program already on it.
#
# ESP-IDF 5.3 must be installed. With IDF_PATH set the environment is used as
# it is; otherwise the tools are found under ~/.espressif as the README's five
# exports find them. The build is machine/esp-idf/build.sol, run with the same
# Sol; build.log and flash.log are kept in the build directory.
#
# esptool resets the board after the flash and the port is opened at once. On
# macOS the CH343 bridge often resets the board again when the port opens;
# either way the console sees the runtime's first line.
unsafe program.
B = use "../../sol/lib/build".

eprint message =
  (r, w) = Stream.writeChunk (unwrap (Utf8.encode "{message}\n")) (unwrap (Stream.stderr 4096));
  _ = Stream.closeWrite w;
  Unit.
die code message = _ = eprint "fpr run: {message}"; _ = Script.exit code; error message.
nowUs u = Sys.mtime Unit / 10.
upto n = if n <= 0 then [] else List.range 0 (n - 1).
textOf bytes = strJoin "" (List.map String.fromCode (Bytes.toList bytes)).
bytesOf text = unwrap (Utf8.encode text).
baseName path = parts = String.split 47 path; List.last parts.
stem name = if String.endsWith ".fpr" name then String.slice name 0 (String.len name - 4) else name.

# ---- options -----------------------------------------------------------------
Opts = Record { prog : String, port : String, out : String, timeout : Int, inputs : List String,
         verbose : Bool, consoleOnly : Bool }.
defaults = { prog = "", port = "", out = "", timeout = 0, inputs = [], verbose = False, consoleOnly = False }.
seconds flag s =
  if s == "" or not (List.all (fn c -> c >= 48 and c <= 57) (String.codes s)) then die 2 "{flag} needs whole seconds, got '{s}'"
  else parseInt s.
parseOpts o argv = case argv of
    [] -> if o.prog == "" then die 2 "usage: run.sol PROGRAM.fpr [--port DEVICE] [--out DIR] [--timeout SECONDS] [--input LINE]... [--verbose] [--console-only]" else o
  | "--verbose" :: rest -> parseOpts { o | verbose = True } rest
  | "-v" :: rest -> parseOpts { o | verbose = True } rest
  | "--console-only" :: rest -> parseOpts { o | consoleOnly = True } rest
  | "--port" :: v :: rest -> parseOpts { o | port = v } rest
  | "--out" :: v :: rest -> parseOpts { o | out = v } rest
  | "-o" :: v :: rest -> parseOpts { o | out = v } rest
  | "--timeout" :: v :: rest -> parseOpts { o | timeout = seconds "--timeout" v } rest
  | "--input" :: v :: rest -> parseOpts { o | inputs = List.append o.inputs [v] } rest
  | a :: rest ->
      if String.startsWith "-" a then die 2 "unknown or incomplete option {a}"
      else if o.prog != "" then die 2 "unexpected argument {a}"
      else parseOpts { o | prog = a } rest.

# ---- ESP-IDF's environment ----------------------------------------------------
# the first entry of a directory, by name, or "" (ESP-IDF installs one version
# of each tool under a directory named after the version)
firstIn dir = case Proc.runNow (ProcessSpec ["ls", dir] "" [] "" 0) of
    Ok (ProcessResult 0 out _) -> (case List.filter (fn n -> n != "") (String.lines out) of n :: _ -> "{dir}/{n}" | [] -> "")
  | _ -> "".
firstMatching dir prefix = case Proc.runNow (ProcessSpec ["ls", dir] "" [] "" 0) of
    Ok (ProcessResult 0 out _) -> (case List.filter (String.startsWith prefix) (String.lines out) of n :: _ -> "{dir}/{n}" | [] -> "")
  | _ -> "".
# what the retired env.sh exported, for the commands this script runs
idfEnv u =
  if B.setting "IDF_PATH" "" != "" then []
  else
    home = B.setting "HOME" "";
    idf = "{home}/.espressif/esp-idf/v5.3.2";
    tools = "{home}/.espressif/tools";
    python = firstMatching "{home}/.espressif/python_env" "idf5.3_py3";
    compiler = firstIn "{tools}/riscv32-esp-elf";
    cmake = firstIn "{tools}/cmake";
    ninja = firstIn "{tools}/ninja";
    rom = firstIn "{tools}/esp-rom-elfs";
    (if python == "" or compiler == "" or cmake == "" or ninja == "" then
       die 1 "ESP-IDF 5.3 was not found: set IDF_PATH and PATH (machine/esp-idf/README.md), or install it under ~/.espressif"
     else [("IDF_PATH", idf), ("IDF_PYTHON_ENV_PATH", python), ("ESP_ROM_ELF_DIR", "{rom}/"),
           ("PATH", "{python}/bin:{idf}/tools:{compiler}/riscv32-esp-elf/bin:{cmake}/CMake.app/Contents/bin:{cmake}/bin:{ninja}:{B.setting "PATH" ""}")]).

# ---- the board's port -----------------------------------------------------------
serialDevices u = case Proc.runNow (ProcessSpec ["ls", "/dev"] "" [] "" 0) of
    Ok (ProcessResult 0 out _) ->
      List.map (fn n -> "/dev/{n}") (List.filter (fn n -> String.startsWith "cu.usbmodem" n or String.startsWith "cu.usbserial" n
        or String.startsWith "ttyACM" n or String.startsWith "ttyUSB" n) (String.lines out))
  | _ -> [].
portOf o =
  named = (if o.port != "" then o.port else B.setting "FPR_ESP_PORT" "");
  if named != "" then named
  else case serialDevices Unit of
      [one] -> one
    | found -> die 1 "say which serial port the board is on (--port or FPR_ESP_PORT); found: {if found == [] then "none" else String.join " " found}".

# ---- build and flash ------------------------------------------------------------
# a command with both its streams in a log file; its exit status
logged log dir env argv =
  wrapped = ["sh", "-c", "log=$1; shift; exec \"$@\" >\"$log\" 2>&1", "fpr-run", log] + argv;
  case Proc.runNow (ProcessSpec wrapped dir env "" 0) of
    Ok (ProcessResult code _ _) -> code
  | Err why -> die 1 "{argv ! 0}: {str why}".
streamed dir env argv = case Proc.streamNow (ProcessSpec argv dir env "" 0) of
    Ok code -> code
  | Err why -> die 1 "{argv ! 0}: {str why}".
tailOf log n = case Proc.runNow (ProcessSpec ["tail", "-{n}", log] "" [] "" 0) of
    Ok (ProcessResult _ out _) -> eprint (String.trim out)
  | _ -> Unit.
errorsOf log = case Proc.runNow (ProcessSpec ["sh", "-c", "grep -aE 'error|Error|FAILED' \"$1\" | tail -20", "fpr-run", log] "" [] "" 0) of
    Ok (ProcessResult _ out _) -> (if String.trim out == "" then tailOf log 20 else eprint (String.trim out))
  | _ -> Unit.

build o root out env =
  argv = ["{root}/fpr", "sol", "{root}/machine/esp-idf/build.sol", o.prog, out];
  code = (if o.verbose then streamed root env argv else logged "{out}/build.log" root env argv);
  if code == 0 then Unit
  else if o.verbose then die 1 "the build failed"
  else _ = errorsOf "{out}/build.log"; die 1 "the build failed ({out}/build.log)".

flash o out port env =
  argv = ["python", "-m", "esptool", "--chip", "esp32p4", "-p", port, "-b", "460800",
          "--before", "default_reset", "--after", "hard_reset", "write_flash", "@flash_args"];
  code = (if o.verbose then streamed "{out}/idf" env argv else logged "{out}/flash.log" "{out}/idf" env argv);
  if code == 0 then Unit
  else if o.verbose then die 1 "flashing failed"
  else _ = tailOf "{out}/flash.log" 5; die 1 "flashing failed ({out}/flash.log)".

# --console-only: esptool's reset alone. Opening the port does not always reset
# the board, so a program that has already ended would never be heard.
reset port env =
  argv = ["python", "-m", "esptool", "--chip", "esp32p4", "-p", port, "--before", "default_reset", "--after", "hard_reset", "chip_id"];
  case Proc.runNow (ProcessSpec argv "" env "" 0) of
    Ok (ProcessResult 0 _ _) -> Unit
  | Ok (ProcessResult code out err) -> _ = eprint (String.trim (out + err)); die 1 "the board did not reset (esptool exit {code})"
  | Err why -> die 1 "esptool: {str why}".

# ---- the console ------------------------------------------------------------------
# without ANSI colour sequences (ESC [ ... letter) and carriage returns
plain line = plainGo (String.codes line) [] |> List.rev |> List.map String.fromCode |> strJoin "".
plainGo codes acc = case codes of
    [] -> acc
  | 27 :: 91 :: rest -> plainGo (afterSequence rest) acc
  | 13 :: rest -> plainGo rest acc
  | c :: rest -> plainGo rest (c :: acc).
afterSequence codes = case codes of
    [] -> []
  | c :: rest -> if (c >= 48 and c <= 57) or c == 59 then afterSequence rest else rest.
# an ESP-IDF log line "L (12345) tag: ..." -> its level letter, else ""
idfLevel line =
  close = String.indexOf ") " line;
  level = String.slice line 0 1;
  if String.len line > 5 and (level == "I" or level == "W" or level == "E" or level == "D") and String.slice line 1 3 == " ("
     and close > 3 and List.all (fn c -> c >= 48 and c <= 57) (String.codes (String.slice line 3 close)) then level
  else "".
# "[fpr] program ended (status N)" -> N, else -1
endedStatus line =
  head = "[fpr] program ended (status ";
  if not (String.startsWith head line) then 0 - 1
  else
    digits = leadingDigits (String.codes (String.slice line (String.len head) (String.len line)));
    (if digits == [] then 0 - 1 else parseInt (strJoin "" (List.map String.fromCode digits))).
leadingDigits codes = case codes of
    c :: rest -> if c >= 48 and c <= 57 then c :: leadingDigits rest else []
  | [] -> [].

Watch = Record { pending : String, started : Bool, typed : Bool }.

typeInputs inputs s = List.fold (fn port line ->
    (r, p2) = Serial.write (bytesOf "{line}\r") port;
    _ = Sys.sleepUs 50000;
    p2) s inputs.

# one line of the console; a status when the run is over, else -1
consoleLine o started line =
  status = endedStatus line;
  level = idfLevel line;
  if not started then 0 - 1
  else if String.startsWith "rst:" line or String.indexOf "Guru Meditation" line >= 0 then
    _ = eprint "fpr run: the board reset under the program: {line}";
    # FP-RISC code has no breakpoints and no debugger is attached: this is the
    # watchpoint on the running actor's stack bottom
    _ = (if String.indexOf "(Breakpoint)" line >= 0 then
           eprint "fpr run: that is the stack guard: C code on an actor's stack ran past its bottom (machine/esp-idf/hal.c hal_actor_stack)"
         else Unit);
    2
  else if status >= 0 then status
  else if level != "" then _ = (if level == "E" or o.verbose then eprint line else Unit); 0 - 1
  else if String.startsWith "[fpr] " line then _ = eprint line; 0 - 1
  else _ = print line; 0 - 1.

watch o deadline st s =
  nl = String.indexOf "\n" st.pending;
  if nl >= 0 then
    line = plain (String.slice st.pending 0 nl);
    rest = String.slice st.pending (nl + 1) (String.len st.pending);
    starts = not st.started and String.startsWith "[fpr] " line;
    started = st.started or starts;
    # typed before the runtime is up, input would meet a board still booting,
    # whose console driver discards what came before it (main.c flushes it)
    s2 = (if starts and not st.typed then typeInputs o.inputs s else s);
    status = (if starts then (_ = eprint line; 0 - 1) else consoleLine o st.started line);
    (if status >= 0 then _ = Serial.close s2; status
     else watch o deadline { pending = rest, started = started, typed = st.typed or starts } s2)
  else if deadline > 0 and nowUs Unit >= deadline then
    _ = Serial.close s;
    _ = eprint "fpr run: the timeout was reached; the program was still running";
    124
  else
    (r, s2) = Serial.read 4096 100 s;
    case r of
      Ok chunk -> watch o deadline { st | pending = st.pending + textOf chunk } s2
    | Err why -> _ = Serial.close s2; die 1 "serial port: {why}".

console o port =
  limit = (if o.timeout > 0 then o.timeout else (t = B.setting "FPR_ESP_TIMEOUT" ""; if t == "" then 0 else seconds "FPR_ESP_TIMEOUT" t));
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> die 1 "{port}: {why}");
  deadline = (if limit > 0 then nowUs Unit + limit * 1000000 else 0);
  watch o deadline { pending = "", started = False, typed = False } s.

main u =
  o = parseOpts defaults (args Unit);
  root = (case Proc.runNow (ProcessSpec ["pwd", "-P"] "" [] "" 0) of Ok (ProcessResult 0 out _) -> String.trim out | _ -> die 1 "pwd failed");
  prog = (if String.startsWith "/" o.prog then o.prog else "{root}/{o.prog}");
  named = (if o.out != "" then o.out else B.setting "FPR_ESP_OUT" "");
  out = (if named == "" then "{root}/build/esp-idf/{stem (baseName prog)}" else if String.startsWith "/" named then named else "{root}/{named}");
  o2 = { o | prog = prog };
  port = portOf o2;
  _ = (if o2.consoleOnly then reset port (idfEnv Unit) else
         env = idfEnv Unit;
         _ = Proc.runNow (ProcessSpec ["mkdir", "-p", out] "" [] "" 0);
         _ = build o2 root out env;
         flash o2 out port env);
  console o2 port.

>! Script.exit (main Unit).
