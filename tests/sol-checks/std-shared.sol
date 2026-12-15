# One library for FP-RISC and Sol (docs/2026-11-27-SOL-STD-LIBRARIES.md): each
# file in tests/shared is ONE source, run natively and as a Sol script, and the
# two runs must print the same bytes and end with the same exit status.
# - jsondoc: std/jsondoc (it replaced sol/lib/json) parses, reshapes, renders
# - json: std/json (the Map model) decodes and renders non-ASCII text, \u escapes
#   and surrogate pairs included, to the same bytes
# - ui: a std/ui page lowers to the same std/view statics and stylesheet
# - test-exit: std/test (it replaced sol/lib/test) reports the same, and main's
#   Int is the exit status on both sides
# - bytes: native Bytes/Utf8 (core/prelude.fpr) answer as Sol's builtins do
# - sha: std/sha (Builtin) gives the same SHA-256 and SHA-1 at block boundaries
# - config: std/config layers defaults, a JSON file, CFGT_* variables and --flags
#   the same way, reading through std/hostfs (fileReadIfPresent, Sys.env)
H = use "helpers".
sameBothWays root work env name =
  src = "{root}/tests/shared/{name}.fpr";
  ProcessResult bc bo be = H.call ["{root}/fpr","build",src,"-o","{work}/{name}"] env 600000;
  _ = (if bc != 0 then error "{name}: native build failed\n{bo}{be}" else Unit);
  _ = (case Fs.copyPublishNow src "{work}/{name}.sol" 65536 False of Ok _ -> Unit | Err why -> error "{name}: copy failed: {why}");
  (nc, no, ne) = H.callBytes ["{work}/{name}"] env 120000;
  (sc, so, se) = H.callBytes ["{root}/fpr","sol","{work}/{name}.sol"] env 300000;
  _ = (if nc != sc then error "{name}: exit status native {nc}, Sol {sc}\n{H.text ne}{H.text se}" else Unit);
  _ = (if no != so then error "{name}: native and Sol print different bytes\n{H.text ne}{H.text se}" else Unit);
  nc.
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-std-shared";
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache"),("CFGT_HOST","from-env")];
  codes = List.map (sameBothWays root work env) ["jsondoc","json","ui","test-exit","parmap","bytes","sha","config","traversals"];
  _ = (if codes != [0,0,0,1,0,0,0,0,0] then error "std-shared: exit statuses {codes}, want 0 0 0 1 0 0 0 0 0" else Unit);
  print "std shared: std/jsondoc, std/json, std/ui, std/test, parMap, Bytes, std/sha, std/config and traversals, one source natively and in Sol, identical bytes and exit status PASS".
>! main Unit.
