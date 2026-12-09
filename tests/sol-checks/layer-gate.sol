# The std layer gate (compiler/Layers.hs, docs/2026-12-09-STD-LAYER-GATE.md):
# the compiler walks the resolved import graph and refuses a layered module
# above the DECLARED profile, a layered module importing above its own layer,
# and a module beside a layer catalogue that has no row in it. Each fixture in
# tests/layer-gate/ is one of those, or the admitted case next to it. An
# admitted case need not compile for other reasons; it must not be refused by
# the gate.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
compileCase root work system flags name =
  ProcessResult code out err = H.call (List.concat [["{root}/fpr","compile","--system={system}","--check-only"], flags, ["{root}/tests/layer-gate/{name}.fpr","/dev/null"]]) (env root work) 180000;
  (code, out + err).
gated text = Str.contains "cannot import" text or Str.contains "no row in" text or Str.contains "unknown layer" text.
admitted root work system flags label name =
  (code, text) = compileCase root work system flags name;
  if gated text then _ = print "FAIL {label}: the gate refused it\n{text}"; [label] else _ = print "PASS {label}"; [].
refused root work system flags label name needles =
  (code, text) = compileCase root work system flags name;
  missing = List.filter (fn n -> not (Str.contains n text)) needles;
  if code == 0 then _ = print "FAIL {label}: compiled; the gate should refuse it\n{text}"; [label]
  else if missing != [] then _ = print "FAIL {label}: the error lacks {missing}\n{text}"; [label]
  else _ = print "PASS {label}"; [].
>! root = H.root Unit; work = tempDir "fpr-layer-gate";
  failed = List.concat [
    admitted root work "bare-metal" [] "builtin reaches core" "builtin-order",
    refused root work "bare-metal" [] "builtin reaches base" "builtin-file" ["builtin-file.fpr:3: profile builtin cannot import Base module std/file", "This profile allows Core and Builtin.", "`profile base.`"],
    admitted root work "posix" [] "base reaches base" "base-file",
    refused root work "posix" [] "base reaches extbase" "base-mvu" ["base-mvu.fpr:3: profile base cannot import ExtBase module std/mvu", "This profile allows Core, Builtin and Base."],
    # an unused import, reached through a helper: the chain is in the message
    refused root work "bare-metal" [] "unused transitive import" "transitive" ["helper/reads.fpr:1: profile builtin cannot import Base module std/file", "transitive.fpr:3 -> ", "helper/reads.fpr:1 -> std/file"],
    # one graph under two root profiles, on one cache; none declared = no ceiling
    admitted root work "posix" [] "no declared profile" "undeclared-mvu",
    refused root work "posix" ["--profile=base"] "the flag declares base" "undeclared-mvu" ["profile base cannot import ExtBase module std/mvu"],
    admitted root work "posix" ["--profile=extbase"] "the flag declares extbase" "undeclared-mvu",
    admitted root work "posix" [] "no declared profile, again" "undeclared-mvu",
    # a module is layered by the catalogue beside it, not by what its path is called
    admitted root work "bare-metal" [] "a local file named std/file" "lookalike/main",
    # a layered module importing above itself fails whatever the profile
    refused root work "posix" [] "upward edge" "upward" ["lib/low.fpr:1: Builtin module lib/low cannot import Base module lib/high"],
    refused root work "posix" ["--profile=extbase"] "upward edge under extbase" "upward" ["Builtin module lib/low cannot import Base module lib/high"],
    refused root work "posix" [] "no row" "norow" ["lib/norow.fpr: no row in ", "lib/layers.tsv"],
    refused root work "posix" [] "unknown layer word" "norow" ["odd has the unknown layer `platform`"]];
  _ = print "layer-gate: {List.len failed} failures";
  H.settle "layer-gate" root failed.
