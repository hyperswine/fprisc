# The std layer gate (compiler/Layers.hs, docs/2026-12-09-STD-LAYER-GATE.md):
# the compiler walks the resolved import graph and refuses a layered module
# above the program's profile (base when it has no profile line), a layered
# module importing above its own layer, and a module beside a layer catalogue
# that has no row in it. Each fixture in tests/layer-gate/ is one of those, or
# the admitted case next to it. An admitted case need not compile for other
# reasons; it must not be refused by the gate. The sol-*.sol fixtures run the
# same policy through `fpr sol` (Sol.Main.Imports): Sol's profile admits every
# layer, so an upward edge and a missing row are what it refuses. The
# programs in store/ pin modules whose working files are gone, so they resolve
# from store/.fpr/store (found from the working directory); such a blob is
# classified by its hash's row in std/layer-identities.tsv. Its std/os blob
# is std/os as of 0.24.0-dev, whose row is permanent.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
compileCase root work system flags name =
  ProcessResult code out err = H.call (List.concat [["{root}/fpr","compile","--system={system}","--check-only"], flags, ["{root}/tests/layer-gate/{name}.fpr","/dev/null"]]) (env root work) 180000;
  (code, out + err).
gated text = String.contains "cannot import" text or String.contains "no row in" text or String.contains "unknown layer" text.
admitted root work system flags label name =
  (code, text) = compileCase root work system flags name;
  if gated text then _ = print "FAIL {label}: the gate refused it\n{text}"; [label] else _ = print "PASS {label}"; [].
refused root work system flags label name needles =
  (code, text) = compileCase root work system flags name;
  judgeRefused label code text needles.
solCase root work extra name =
  ProcessResult code out err = H.call ["{root}/fpr","sol","{root}/tests/layer-gate/{name}.sol"] (List.append (env root work) extra) 180000;
  (code, out + err).
solRefused root work label name needles = (code, text) = solCase root work [] name; judgeRefused label code text needles.
solAdmitted root work extra label name want =
  (code, text) = solCase root work extra name;
  if gated text and extra == [] then _ = print "FAIL {label}: the gate refused it\n{text}"; [label]
  else if not (String.contains want text) then _ = print "FAIL {label}: wanted {want}\n{text}"; [label]
  else _ = print "PASS {label}"; [].
storeCase root work system extra name =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["{root}/fpr","compile","--system={system}","--check-only","{name}.fpr","/dev/null"] "{root}/tests/layer-gate/store" (List.append (env root work) extra) "" 180000));
  (code, out + err).
storeRefused root work system label name needles = (code, text) = storeCase root work system [] name; judgeRefused label code text needles.
storeAdmitted root work system extra label name want =
  (code, text) = storeCase root work system extra name;
  if gated text then _ = print "FAIL {label}: the gate refused it\n{text}"; [label]
  else if not (String.contains want text) then _ = print "FAIL {label}: wanted {want}\n{text}"; [label]
  else _ = print "PASS {label}"; [].
judgeRefused label code text needles =
  missing = List.filter (fn n -> not (String.contains n text)) needles;
  if code == 0 then _ = print "FAIL {label}: compiled; the gate should refuse it\n{text}"; [label]
  else if missing != [] then _ = print "FAIL {label}: the error lacks {missing}\n{text}"; [label]
  else _ = print "PASS {label}"; [].
builtinCore root work =
  (code, text) = compileCase root work "bare-metal" [] "builtin-mvu";
  if code == 0 then _ = print "PASS builtin MVU core"; []
  else _ = print "FAIL builtin MVU core\n{text}"; ["builtin MVU core"].
>! root = H.root Unit; work = tempDir "fpr-layer-gate";
  failed = List.concat [
    builtinCore root work,
    refused root work "bare-metal" [] "builtin refuses Game" "builtin-game" ["profile builtin cannot import ExtBase module std/game"],
    refused root work "bare-metal" [] "builtin refuses Live" "builtin-live" ["profile builtin cannot import ExtBase module std/live"],
    refused root work "posix" [] "Live refuses a game effect" "../mvu/game-effect-live" ["I expected `M.App", "(Live.Cmd a)", "but it has type `M.App", "G.Effect"],
    refused root work "posix" [] "Game refuses a terminal listener" "../mvu/term-sub-game" ["I expected `M.App", "G.Sub`", "but it has type `M.App", "(T.Sub T.Key)`"],
    admitted root work "bare-metal" [] "builtin reaches core" "builtin-order",
    refused root work "bare-metal" [] "builtin reaches base" "builtin-file" ["builtin-file.fpr:3: profile builtin cannot import Base module std/file", "This profile allows Core and Builtin.", "`profile base.`"],
    admitted root work "posix" [] "base reaches base" "base-file",
    refused root work "posix" [] "base reaches extbase" "base-mvu" ["base-mvu.fpr:3: profile base cannot import ExtBase module std/gameframe", "This profile allows Core, Builtin and Base."],
    # an unused import, reached through a helper: the chain is in the message
    refused root work "bare-metal" [] "unused transitive import" "transitive" ["helper/reads.fpr:1: profile builtin cannot import Base module std/file", "transitive.fpr:3 -> ", "helper/reads.fpr:1 -> std/file"],
    # one graph under three root profiles, on one cache; no profile line = base
    refused root work "posix" [] "no profile line is base" "undeclared-mvu" ["undeclared-mvu.fpr:2: a program with no profile line is base, and cannot import ExtBase module std/gameframe", "`profile extbase.`"],
    refused root work "posix" ["--profile=base"] "the flag declares base" "undeclared-mvu" ["profile base cannot import ExtBase module std/gameframe"],
    admitted root work "posix" ["--profile=extbase"] "the flag declares extbase" "undeclared-mvu",
    # The project's fpr.toml names the profile of a file that has no line.
    # It used to give only the features, so an extbase project compiled as base.
    admitted root work "posix" [] "the project declares extbase" "project-extbase/undeclared",
    admitted root work "posix" ["--profile=extbase"] "the flag repeats the project" "project-extbase/undeclared",
    refused root work "posix" ["--profile=base"] "the flag contradicts the project" "project-extbase/undeclared" ["the project's fpr.toml gives files without a profile line `profile = \"extbase\"`, but the command line asks for base"],
    refused root work "posix" [] "the file's line wins over the project" "project-extbase/declared" ["declared.fpr:3: profile base cannot import ExtBase module std/gameframe"],
    refused root work "posix" [] "the project declares base" "project-base/undeclared" ["undeclared.fpr:2: profile base cannot import ExtBase module std/gameframe"],
    refused root work "posix" [] "no profile line, again" "undeclared-mvu" ["a program with no profile line is base"],
    refused root work "posix" [] "an unsafe program is told unsafe extbase" "unsafe-undeclared" ["unsafe-undeclared.fpr:4: a program with no profile line is base, and cannot import ExtBase module std/gameframe", "`unsafe extbase.`"],
    # a module is layered by the catalogue beside it, not by what its path is called
    admitted root work "bare-metal" [] "a local file named std/file" "lookalike/main",
    # a layered module importing above itself fails whatever the profile
    refused root work "posix" [] "upward edge" "upward" ["lib/low.fpr:1: Builtin module lib/low cannot import Base module lib/high"],
    refused root work "posix" ["--profile=extbase"] "upward edge under extbase" "upward" ["Builtin module lib/low cannot import Base module lib/high"],
    refused root work "posix" [] "no row" "norow" ["lib/norow.fpr: no row in ", "lib/layers.tsv"],
    refused root work "posix" [] "unknown layer word" "norow" ["odd has the unknown layer `platform`"],
    # the same policy on Sol's import path
    solRefused root work "Sol: upward edge" "sol-upward" ["lib/low.fpr:1: Builtin module lib/low cannot import Base module lib/high"],
    solRefused root work "Sol: no row" "sol-norow" ["lib/norow.fpr: no row in ", "lib/layers.tsv"],
    solAdmitted root work [] "Sol admits every layer" "sol-admitted" "7",
    # a pinned std module from the .fpr store, by its hash's row
    storeRefused root work "bare-metal" "a store blob is classified by its hash" "pinned-builtin" ["pinned-builtin.fpr:5: profile builtin cannot import Base module std/os#b3:c37c2d68…", "`profile base.`"],
    storeAdmitted root work "posix" [] "the same blob under base" "pinned-base" "vendor/os#b3:c37c2d68… resolved from .fpr store",
    storeAdmitted root work "bare-metal" [] "a blob whose hash has no row" "pinned-unlisted" "vendor/k#b3:c0c749ac… resolved from .fpr store",
    storeAdmitted root work "bare-metal" [("FPR_LAYER_GATE","report")] "report mode names it" "pinned-unlisted" "std/layer-identities.tsv has no row for its hash: its layer is not known",
    solAdmitted root work [("FPR_LAYER_GATE","report")] "Sol report mode prints and goes on" "sol-upward" "lib/low.fpr:1: Builtin module lib/low cannot import Base module lib/high\n  Imports between layered modules only go down"];
  print "layer-gate: {List.len failed} failures" >>
  H.settle "layer-gate" root failed.
