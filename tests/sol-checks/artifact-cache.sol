# Unrelated root contracts must reuse unit keys. A changed dependency must
# still be checked, including on a warm executable cache.
H = use "helpers".
L = use "../../tools/linux-cache".
put path text = writeNow path text.
invoke root work argv =
  ProcessResult code out err = H.call (("{root}/fpr" :: argv))
    [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")] 120000;
  if code == 0 then out else error "{argv}: {out}{err}".
source bound = "M = use \"m\".\npositive : (x : Int | x > {bound}) -> Int .\npositive x = x + 1.\nmain = print (positive (M.f 1)).\n".
dependency bound = "f : (x : Int | x > {bound}) -> Int .\nf x = x + 10.\n".
keys work =
  ProcessResult code out err = H.call ["ls","-1","{work}/cache/fpr/build/units"] [] 5000;
  if code == 0 and out != "" then out else error "no units: {err}".
>! root = H.root Unit;
  work = tempDir "artifact-cache";
  src = "{work}/main.fpr";
  lib = "{work}/m.fpr";
  _ = put lib (dependency 0) >>
      put src (source 0);
  _ = (if invoke root work ["run",src] == "12\n" then Unit else error "cold result");
  before = keys work;
  _ = put src (source 1);
  _ = (if invoke root work ["run",src] == "12\n" and keys work == before then Unit else error "unrelated contract invalidated units");
  _ = put lib (dependency 1);
  ProcessResult code out err = H.call ["{root}/fpr","run",src]
    [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")] 120000;
  _ = (if code != 0 and String.contains "PRECONDITION" (out + err) then Unit else error "stale contract: {out}{err}");
  _ = invoke root work ["cache","doctor"] >>
      invoke root work ["cache","gc","--max-mib=0","--dry-run"];
  _ = (if keys work == before then Unit else error "dry run removed units");
  _ = invoke root work ["cache","gc","--max-mib=0"] >>
      put lib (dependency 0);
  _ = (if invoke root work ["run",src] == "12\n" then Unit else error "rebuild after GC");
  _ = (if L.packages "/home/u" "" == "/home/u/.cache/fprisc-linux/packages" and
    L.packages "/home/u" "/custom" == "/custom/cabal/packages" then Unit else error "Linux package cache");
  print "artifact cache PASS".
