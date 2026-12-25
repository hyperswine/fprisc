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
# - livefields: what a std/live server writes of a model, and reads back
#   (std/livefields, std/kvlines)
# - describe: `@T.codec` says what a value may be, and reads and writes one
# - apischeme: an API's scheme, OpenAPI document, reference and client are made of
#   the same text on both sides, so a script can make a client the server would
# - names: a module that defines a built-in's name keeps it to itself (std/wire)
# - wire-numbers: numbers of any length in std/wire's binary form, against bytes from
#   another encoder
# - program: std/program's arguments, name, environment, input, output and exit.
#   Sol runs this one under its own .fpr name: it reads standard input, which
#   only a portable program's `main` may do as the one statement it is
H = use "helpers".
# (program, exit status, the extension Sol finds it under)
programs = [("jsondoc",0,"sol"),("json",0,"sol"),("ui",0,"sol"),("test-exit",1,"sol"),("parmap",0,"sol"),("bytes",0,"sol"),
  ("sha",0,"sol"),("wire-numbers",0,"sol"),("config",0,"sol"),("traversals",0,"sol"),("livefields",0,"sol"),("names",0,"sol"),
  ("describe",0,"sol"),("apischeme",0,"sol"),("program",7,"fpr")].
build root work env (name, _, _) = (name, ["{root}/fpr","build","{root}/tests/shared/{name}.fpr","-o","{work}/{name}"], "", env, 600000).
copy root work (name, _, ext) = case Fs.copyPublishNow "{root}/tests/shared/{name}.fpr" "{work}/{name}.{ext}" 65536 False of
    Ok _ -> Unit | Err why -> error "{name}: copy failed: {why}".
native work env (name, _, _) = (name, ["{work}/{name}"], work, env, 120000).
script root work env (name, _, ext) = (name, ["{root}/fpr","sol","{work}/{name}.{ext}"], work, env, 300000).
same ((name, want, _), ((_, nc, no, ne), (_, sc, so, se))) =
  _ = (if nc != sc then error "{name}: exit status native {nc}, Sol {sc}\n{ne}{se}" else Unit);
  _ = (if no != so then error "{name}: native and Sol print different bytes\n{ne}{se}" else Unit);
  if nc == want then Unit else error "{name}: exit status {nc}, want {want}\n{ne}".
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-std-shared"; slots = H.cpus Unit;
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache"),("CFGT_HOST","from-env")];
  _ = List.map (fn (name, code, out, err) -> if code == 0 then Unit else error "{name}: native build failed\n{out}{err}")
        (H.parallel slots (List.map (build root work env) programs));
  _ = List.map (copy root work) programs;
  natives = H.parallelBytes slots (List.map (native work env) programs);
  scripts = H.parallelBytes slots (List.map (script root work env) programs);
  _ = List.map same (List.zip programs (List.zip natives scripts));
  print "std shared: {String.join ", " (List.map (fn (name, _, _) -> name) programs)}: one source natively and in Sol, identical bytes and exit status PASS".
>! main Unit.
