# examples.sol: the ESP32-P4 examples on an attached board, through run.sol.
# The Sol port of the retired tests/check_esp_board.py (removed by the
# Sol-only cutover, commit 1b4aca16). From the repository root:
#
#   ./fpr sol machine/esp-idf/examples.sol [--quick] [--port DEVICE] [--only NAME,NAME...]
#
# Opt-in hardware regression: it flashes the board (each example replaces the
# last) and needs ESP-IDF 5.3 (run.sol finds it). --quick leaves out the radio
# examples (about three minutes of the run); --only runs the named cases.
# Each check is the program's own exit status and what it printed, exactly as
# a posix program is checked: the board is the host. The port is --port, else
# FPR_ESP_PORT, else the one USB serial device attached.
# Exit status: 0 every case passed, 1 a case failed, 2 usage.
unsafe program.

eprint message =
  (r, w) = Stream.writeChunk (unwrap (Utf8.encode "{message}\n")) (unwrap (Stream.stderr 4096));
  _ = Stream.closeWrite w;
  Unit.
die code message = _ = eprint "esp board: {message}"; _ = Script.exit code; error message.
lastChars n s = if String.len s <= n then s else String.slice s (String.len s - n) (String.len s).

# name, expected exit status, lines that must be printed, lines that must not,
# what stderr must hold, input lines, build directory, timeout in seconds
# (0 for none), build settings, and what a pass shows
Case = Record { name : String, status : Int, must : List String, mustNot : List String, errMust : List String,
         inputs : List String, out : String, timeout : Int, env : List (String, String), says : String }.
plainCase name must says = { name = name, status = 0, must = must, mustNot = [], errMust = [], inputs = [],
                             out = "suite", timeout = 0, env = [], says = says }.

board = [
  plainCase "cores" ["worker 0: core 0 -> 0", "worker 1: core 1 -> 1", "parallel speedup", "cross-core round trips"]
    "actors pinned to both cores, parallel speedup, cross-core round trips",
  plainCase "gpio" ["GPIOs; configuration and level now", "sampler on core 0", "sampler on core 1"]
    "every pin read from its registers, sampled from both cores",
  plainCase "files" ["tree: create, write, append, lines, info, rename, exists passed", "patched at byte 1000",
                     "both cores: 200 appends at once", "errors: missing file -> No such file or directory"]
    "FAT at /data through std/file and std/dir, appends from both cores",
  { plainCase "console" ["you said \"hello\" (5 characters; line 1)", "you said \"wörld\" (6 characters; line 2)", "read 2 line(s); exiting"]
      "std/program over the serial console, lines in, Program.exit 3 is the status"
    | status = 3, mustNot = ["MUST NOT PRINT"], inputs = ["hello", "wörld", "quit"] },
  plainCase "load" ["4 at once: 4 connected", "8 at once: 8 connected", "12 at once: 12 connected"]
    "12 loopback connections held at once (24 sockets), echo on each",
  { plainCase "posix-poller" ["80 stops, duplicate waiter cancellation passed", "10 TCP exchanges through Stream.readOn and Poller.await passed"]
      "shared sockets, streams, poller and watcher lifecycle on loopback"
    | out = "suite-io-smoke", env = [("FPR_ESP_IO_SMOKE", "1")] },
  { plainCase "stack-guard" ["32 KiB of C frames on an actor stack: fine"]
      "C code past an actor's stack bottom is a named fault (watchpoint), not a quiet write"
    | status = 2, mustNot = ["NOT CAUGHT"], errMust = ["that is the stack guard"], out = "suite-guard", timeout = 60,
      env = [("FPR_ESP_IO_SMOKE", "1"), ("FPR_ESP_STACK_GUARD", "1")] },
  plainCase "deep-stack" ["actor 0: deep 100000, list sum 200010000", "actor 1: deep 100000, list sum 200010000",
                          "deep stacks: both actors grew past their first segment and kept their data"]
    "FP-RISC stacks grow past their first 64 KiB segment on both cores, data intact"
].
radio = [
  plainCase "wifi" ["radio: station ", "network(s) in", "while Wi-Fi jobs ran", "access point fpr-p4-test on channel 6, wpa2, at 192.168.4.1"]
    "typed info, scan while another core runs, WPA2 access point",
  plainCase "ble" ["advertising as fpr-p4-ble from", "an over-long name: a BLE advertising name is 1 to 26 bytes", "scan: "]
    "advertise, over-long name refused, three scans",
  { plainCase "ap-server" ["password rule: short password, 33-byte SSID and non-hex key refused",
                           "self-test: the page answered on 192.168.4.1:80", "READY: join fpr-p4-test"]
      "password rule, HTTP through std/httpcore on the access point, self-test"
    | status = 124, timeout = 45 }
].

Opts = Record { quick : Bool, port : String, only : List String }.
parseOpts o argv = case argv of
    [] -> o
  | "--quick" :: rest -> parseOpts { o | quick = True } rest
  | "--port" :: v :: rest -> parseOpts { o | port = v } rest
  | "--only" :: v :: rest -> parseOpts { o | only = List.filter (fn n -> n != "") (String.split 44 v) } rest
  | a :: _ -> die 2 "usage: examples.sol [--quick] [--port DEVICE] [--only NAME,NAME...] (got {a})".

# one case on the board: True for a pass
runCase root port c =
  argv = ["{root}/fpr", "sol", "{root}/machine/esp-idf/run.sol", "machine/esp-idf/examples/{c.name}.fpr",
          "--out", "build/esp-idf/{c.out}"]
    + (if port == "" then [] else ["--port", port])
    + (if c.timeout > 0 then ["--timeout", "{c.timeout}"] else [])
    + List.concat (List.map (fn line -> ["--input", line]) c.inputs);
  case Proc.runNow (ProcessSpec argv root c.env "" 1200000) of
    Err why -> _ = print "{c.name}: FAIL: {str why}"; False
  | Ok (ProcessResult status out err) ->
      missing = List.filter (fn m -> String.indexOf m out < 0) c.must;
      present = List.filter (fn m -> String.indexOf m out >= 0) c.mustNot;
      unsaid = List.filter (fn m -> String.indexOf m err < 0) c.errMust;
      if status == c.status and missing == [] and present == [] and unsaid == [] then
        _ = print "{c.name}: {c.says}: PASS"; True
      else
        _ = print "{c.name}: FAIL: status {status} (expected {c.status}); missing {missing}; must not print {present}; stderr lacks {unsaid}";
        _ = print "--- stdout\n{out}\n--- stderr\n{lastChars 3000 err}";
        False.

main u =
  o = parseOpts { quick = False, port = "", only = [] } (args Unit);
  root = (case Proc.runNow (ProcessSpec ["pwd", "-P"] "" [] "" 0) of Ok (ProcessResult 0 out _) -> String.trim out | _ -> die 1 "pwd failed");
  all = board + radio;
  unknown = List.filter (fn n -> not (List.any (fn c -> c.name == n) all)) o.only;
  _ = (if unknown == [] then Unit else die 2 "no such case: {String.join ", " unknown}");
  chosen = (if o.only != [] then List.filter (fn c -> List.any (fn n -> n == c.name) o.only) all
            else if o.quick then board else all);
  results = List.map (fn c -> runCase root o.port c) chosen;
  failed = List.len (List.filter (fn ok -> not ok) results);
  if failed == 0 then _ = print "PASS: {List.len chosen} board cases"; 0
  else _ = print "FAIL: {failed} of {List.len chosen} board cases"; 1.

>! Script.exit (main Unit).
