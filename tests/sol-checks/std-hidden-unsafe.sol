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
  body = Str.slice line 4 (Str.len line);
  at = Str.split 58 body;
  (case at of
      path :: _ :: rest ->
        file = Str.trim path;
        prefix = "{root}/std/";
        modName = (if Str.startsWith prefix file then Str.slice file (Str.len prefix) (Str.len file - 4) else file);
        what = Str.trim (Str.join ":" rest);
        fnName = (case Str.split 64 what of n :: _ -> (case Str.split 32 n of m :: _ -> m | [] -> n) | [] -> what);
        "{modName}:{fnName}"
    | _ -> body).
check root work e modName =
  probe = "{work}/probe-{Str.replace "/" "-" modName}.fpr";
  # extbase: a program with no profile line is base, and the layer gate keeps ExtBase modules from it
  _ = H.writeFile probe (unwrap (Utf8.encode "profile extbase.\nX = use \"std/{modName}\".\n"));
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix","--check-only","--prelude={root}/core/prelude.fpr",probe,"/dev/null"] e 300000;
  said = Str.lines (out + err);
  safety = List.filter (fn l -> Str.startsWith "  * " l and (Str.contains " is unsafe " l or Str.contains " is declared unsafe " l)) said;
  (if code == 0 then _ = print "PASS std/{modName}"; []
   else if safety == [] then _ = print "FAIL std/{modName}: exit {code}\n{out}{err}"; ["{modName}:compile"]
   else _ = print "FAIL std/{modName}:\n{Str.join "\n" safety}"; List.map (finding root) safety).
modulesIn root dir prefix = List.map (fn n -> "{prefix}{Str.slice n 0 (Str.len n - 4)}")
  (List.filter (fn n -> Str.endsWith ".fpr" n) (ls "{root}/{dir}")).
>! root = H.root Unit; work = tempDir "fpr-std-hidden-unsafe"; e = env root work;
  modules = List.append (modulesIn root "std" "") (modulesIn root "std/tangnano20k" "tangnano20k/");
  failed = List.concat (List.map (check root work e) modules);
  _ = print "std hidden unsafety: {List.len modules} modules, {List.len failed} findings";
  H.settle "std-hidden-unsafe" root failed.
