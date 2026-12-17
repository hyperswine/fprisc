# Compare the actual scheduler trace before timing the callback-free loop.
H = use "../sol-checks/helpers".
trial exe chunk steps start weight trace =
  args = List.concat [["env","-u","CHUNK","-u","TRACE","FPR_HARTS=1","STEPS={steps}","INITIAL={start}","WEIGHT={weight}"],
    if chunk then ["CHUNK=1"] else [],if trace then ["TRACE=1"] else [],[exe]];
  ProcessResult code out err = H.call args [] 10000;
  i = String.indexOf "ns=" out;
  if code != 0 or i < 0 then error "probe {code}: {err}" else
    (String.slice out 0 i, parseInt (String.trim (String.slice out (i + 3) (String.len out)))).
pair exe cost steps start =
  (a,_) = trial exe False steps start cost True;
  (b,_) = trial exe True steps start cost True;
  i = String.indexOf "switches=" b;
  switches = if i < 0 then 0 else case String.words (String.slice b (i + 9) (String.len b)) of x :: _ -> parseInt x | _ -> 0;
  if a == b and (steps != 240007 or switches > 2) then Unit else error "fuel mismatch: {steps} {start} {cost}".
sample exe cost i =
  first = i % 2 == 1;
  (a,t) = trial exe first 10000000 99999 cost False;
  (b,u) = trial exe (not first) 10000000 99999 cost False;
  if a != b then error "timed trace mismatch" else if first then (u,t) else (t,u).
median xs = case List.drop 5 (sortListWith (fn a b -> a - b) xs) of n :: _ -> n | _ -> error "no median".
bench exe cost =
  _ = sample exe cost 0;
  times = List.map (sample exe cost) (List.range 1 11);
  a = median (List.map (fn (x,y) -> x) times);
  b = median (List.map (fn (x,y) -> y) times);
  print "weight {cost}: scalar {a} ns, chunk {b} ns, {Num.div a b}x".
>! root = H.root Unit; exe = "{tempDir "fuel-chunks"}/probe";
  ProcessResult code out err = H.call ["{root}/fpr","build","tests/fuel-chunks/turn.fpr","--with","tests/fuel-chunks/probe.c","-o",exe] [("FPR_HOME",root)] 180000;
  _ = if code == 0 then Unit else error "{out}{err}";
  _ = List.map (fn w -> List.map (fn n -> List.map (pair exe w n) [0,1,w,w + 1,31 * w,32 * w,33 * w]) [0,1,31,32,33,240007]) [1,17];
  _ = print "84 matched pairs";
  _ = List.map (bench exe) [1,17]; Unit.
