# No hidden unsafety in std (v1.0 goal amendment §1.6): with the trust list
# switched off (FPR_SAFETY_NO_TRUST=1), every std module type-checks through a
# one-line importer and the safety pass refuses nothing. A recursive function
# carries `: unsafe` (or a measure), a function that leans on one carries the
# marker too, and a marker the analysis finds stale is gone. The trust list
# still decides what callers outside std may lean on; this check only says
# that what it trusts is declared.
# Known gaps are rows "std-hidden-unsafe:<module>:<function>" in
# tests/sol-checks-known-failures.tsv.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_SAFETY_NO_TRUST","1")].
# "  * /abs/std/live.fpr:720: session@1e73... is unsafe ..." -> "live:session"
finding root line =
  body = String.slice line 4 (String.len line);
  at = String.split 58 body;
  (case at of
      path :: _ :: rest ->
        file = String.trim path;
        prefix = "{root}/std/";
        modName = (if String.startsWith prefix file then String.slice file (String.len prefix) (String.len file - 4) else file);
        what = String.trim (String.join ":" rest);
        fnName = (case String.split 64 what of n :: _ -> (case String.split 32 n of m :: _ -> m | [] -> n) | [] -> what);
        "{modName}:{fnName}"
    | _ -> body).
check root work e modName =
  probe = "{work}/probe-{String.replace "/" "-" modName}.fpr";
  # extbase: a program with no profile line is base, and the layer gate keeps ExtBase modules from it
  _ = H.writeFile probe (unwrap (Utf8.encode "profile extbase.\nX = use \"std/{modName}\".\n"));
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix","--check-only","--prelude={root}/core/prelude.fpr",probe,"/dev/null"] e 300000;
  said = String.lines (out + err);
  safety = List.filter (fn l -> String.startsWith "  * " l and (String.contains " is unsafe " l or String.contains " is declared unsafe " l)) said;
  (if code == 0 then _ = print "PASS std/{modName}"; []
   else if safety == [] then _ = print "FAIL std/{modName}: exit {code}\n{out}{err}"; ["{modName}:compile"]
   else _ = print "FAIL std/{modName}:\n{String.join "\n" safety}"; List.map (finding root) safety).
modulesIn root dir prefix = List.map (fn n -> "{prefix}{String.slice n 0 (String.len n - 4)}")
  (List.filter (fn n -> String.endsWith ".fpr" n) (ls "{root}/{dir}")).
>! root = H.root Unit; work = tempDir "fpr-std-hidden-unsafe"; e = env root work;
  modules = List.append (modulesIn root "std" "") (modulesIn root "std/tangnano20k" "tangnano20k/");
  failed = List.concat (List.map (check root work e) modules);
  _ = print "std hidden unsafety: {List.len modules} modules, {List.len failed} findings";
  H.settle "std-hidden-unsafe" root failed.
