# The builtin profile's prelude (core/builtin.fpr, docs/2026-12-09-BUILTIN-PRELUDE.md):
#  - every std module that std/layers.tsv puts at core or builtin type-checks
#    under `profile builtin` on bare metal, with that prelude;
#  - core/builtin.fpr and core/prelude.fpr define no top-level name twice,
#    except the functions the Base prelude replaces (parMapList and parMapListGrain);
#  - one builtin image that imports every one of those modules (a builtin
#    image emits an imported module whole, so each one must link) and uses the
#    prelude links, boots on QEMU virt and prints what it should, std/sha's
#    digests among it. Needs
#    riscv64-unknown-elf-gcc and qemu-system-riscv64: under CI they must be
#    there; elsewhere that part says it was skipped.
# A finding is "builtin-prelude:<item>"; known gaps are rows in
# tests/sol-checks-known-failures.tsv.
H = use "helpers".
replaced = ["parMapList", "parMapListGrain"].
rowOf line = case String.split 9 line of n :: l :: rest -> [(n, l, String.join "\t" rest)] | _ -> [].
catalogue root = List.concat (List.map rowOf (List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines (readPath "{root}/std/layers.tsv")))).
low root = List.concat (List.map (fn r -> (n, l, note) = r; if l == "core" or l == "builtin" then [(n, note)] else []) (catalogue root)).
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
probe work m = "{work}/probe-{String.replace "/" "-" m}.fpr".
typeJob root work m =
  _ = H.writeFile (probe work m) (unwrap (Utf8.encode "profile builtin.\nM = use \"std/{m}\".\nmain = print \"ok\".\n"));
  (m, ["{root}/fpr","compile","--system=bare-metal","--check-only",probe work m,"/dev/null"], work, env root work, 300000).
typeFinding r = (m, code, out, err) = r;
  if code == 0 then [] else _ = print "FAIL {m}: does not type-check under profile builtin\n{out}{err}"; ["type:{m}"].
# a top-level name: the first word of a line that starts in column 0
topName line = if line == "" or String.startsWith "#" line or String.startsWith " " line then [] else
  (case String.split 32 line of
      w :: _ -> if List.any (fn p -> String.startsWith p w) ["}", ")", "(", "|", "]", "-"] then [] else [w]
    | [] -> []).
namesIn path = List.concat (List.map topName (String.lines (readPath path))).
twice root =
  b = namesIn "{root}/core/builtin.fpr";
  base = namesIn "{root}/core/prelude.fpr";
  both = List.filter (fn n -> List.has n base) (List.fold (fn acc n -> if List.has n acc then acc else n :: acc) [] b);
  extra = List.filter (fn n -> not (List.has n replaced)) both;
  gone = List.filter (fn n -> not (List.has n both)) replaced;
  _ = List.map (fn n -> print "FAIL {n}: defined in core/builtin.fpr and core/prelude.fpr") extra >>
      List.map (fn n -> print "FAIL {n}: listed as replaced, but core/prelude.fpr no longer replaces it") gone;
  List.map (fn n -> "twice:{n}") (List.append extra gone).
imageSource mods =
  uses = (fn p -> (i, text) = p; text) (List.fold (fn acc m -> (i, text) = acc; (i + 1, text + "M{i} = use \"std/{m}\".\n")) (0, "") mods);
  "profile builtin.\n" + uses + "L = use \"std/list\".\nS = use \"std/string\".\nSha = use \"std/sha\".\n" +
  "main =\n  xs = L.range 1 10;\n" +
  "  _ = print \"BUILTIN PRELUDE: sum=\{L.sum (L.parMap (fn x -> x * 2) xs)} words=\{L.length (S.split \",\" \"a,b,c\")} at=\{strIndexOf \"c\" \"abc\"} int=\{parseInt \" 42 \"} wire=\{wireToInt (WStr \"17\")} not=\{not False}\";\n" +
  "  _ = print \"BUILTIN SHA: \{Sha.sha256 \"abc\"} \{Sha.sha1 \"abc\"}\";\n" +
  "  print \"BUILTIN PRELUDE BOOTS\".\n".
have tool = ProcessResult code _ _ = H.call ["sh","-c","command -v {tool}"] [] 5000; code == 0.
imageFindings root work mods =
  missing = List.filter (fn t -> not (have t)) ["riscv64-unknown-elf-gcc","qemu-system-riscv64"];
  if missing != [] then (if H.envOr "CI" "" == "" then _ = print "image: SKIPPED, no {missing}"; [] else _ = print "FAIL image: CI has no {missing}"; ["image"])
  else
    src = "{work}/all.fpr";
    _ = H.writeFile src (unwrap (Utf8.encode (imageSource mods)));
    sol = H.envOr "FPR_CHECK_SOL" "sol";
    ProcessResult code out err = H.call ["make","-C",root,"bare-metal-builtin-run","FPRC={root}/fpr","SOL={sol}","PROG={src}","BUILD={work}/image","IMAGE={work}/all.elf"] (env root work) 1200000;
    want = "BUILTIN PRELUDE: sum=110 words=3 at=2 int=42 wire=Ok 17 not=True";
    sha = "BUILTIN SHA: ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad a9993e364706816aba3e25717850c26c9cd0d89d";
    if code == 0 and String.contains want out and String.contains sha out and String.contains "BUILTIN PRELUDE BOOTS" out
      then _ = print "PASS image: {List.len mods} modules link, boot and print"; []
    else _ = print "FAIL image: exit {code}, wanted the lines {want} and {sha}\n{out}{err}"; ["image"].
check : unsafe Unit -> Unit.
check u = root = H.root Unit; work = tempDir "fpr-builtin-prelude";
  mods = low root;
  names = List.map (fn p -> (n, note) = p; n) mods;
  typed = List.concat (List.map typeFinding (H.parallel (H.cpus Unit) (List.map (typeJob root work) names)));
  _ = print "type checks: {List.len names - List.len typed} of {List.len names} core/builtin modules under profile builtin";
  # board drivers are linked by their boards' builds, not into a virt image
  imaged = List.concat (List.map (fn p -> (n, note) = p; if String.contains "board" note then [] else [n]) mods);
  failed = List.concat [typed, twice root, imageFindings root work imaged];
  print "builtin-prelude: {List.len failed} failures" >>
  H.settle "builtin-prelude" root failed.
>! check Unit.
