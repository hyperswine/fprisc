# Resource bounds, stages 1-4 (port of the retired tests/check_cost.py;
# docs/2026-10-02-RESOURCE-BOUNDS.md): the work/alloc equations `fpr build --cost`
# prints for measured, mutual and higher-order recursion; declared bounds checked
# coefficient by coefficient; target manifests; live and loop costs; and the
# examples/todo.fpr report within 60 s. What a verdict assumes, and the prices
# themselves, are cost-verdicts.sol's and cost-prices.sol's.
H = use "helpers".
must what ok detail = if ok then Unit else error "{what}\n{detail}".
after i s = String.slice s i (String.len s).
# the report section after "cost (work" to the next "\nunit ", plus "declared bounds:"
section out start = i = String.indexOf start out; if i < 0 then "" else
  rest = after i out; j = String.indexOf "\nunit " rest; if j < 0 then rest else String.slice rest 0 j.
cost root work src = ProcessResult code out err = H.call ["{root}/fpr","build","--cost",src,"-o","{work}/probe"] [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")] 120000;
  must "{src}: exit {code}" (code == 0) (out + err) >>
  must "{src}: no cost report" (String.contains "cost (work" out) out >>
  section out "cost (work" + (if String.contains "\ndeclared bounds:" out then section out "\ndeclared bounds:" else "").
# "  fn<space...>work  <= X" -> X
workAfter fname l = rest = after (String.len fname + 2) l; t = String.trim rest;
  if String.startsWith "  {fname}" l and String.len rest > 0 and String.isSpace (String.at rest 0) and String.startsWith "work  <= " t then [String.trim (after 9 t)] else [].
workOf report fname = case List.concat (List.map (workAfter fname) (String.lines report)) of w :: _ -> w | [] -> error "no work line for {fname} in\n{report}".
allocLines : unsafe String -> List String -> List String.
allocLines fname ls = case ls of
  a :: b :: rest -> t = String.trim b;
    if String.startsWith "  {fname}" a and String.startsWith "alloc <= " t and String.endsWith " bytes" t then [String.trim (String.slice t 9 (String.len t - 6))] else allocLines fname (b :: rest)
| _ -> [].
allocOf : unsafe String -> String -> String.
allocOf report fname = case allocLines fname (String.lines report) of w :: _ -> w | [] -> error "no alloc line for {fname} in\n{report}".
expect what got want = must "{what}: got {got}, want {want}" (got == want) "".
# the verdict of a bound that computes on Ints of any size, by those operations
small ops = "CONDITIONAL (holds while every Int stays small; unbounded Int: {ops})".
has report needle = must "expected {needle} in the report" (String.contains needle report) report.
outcome root work argv ok needles = ProcessResult code out err = H.call argv [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")] 300000;
  text = out + err;
  _ = must "{argv}: expected {if ok then "accepted" else "refused"}, exit {code}" ((code == 0) == ok) text;
  List.map (fn n -> must "{argv}: expected {n}" (String.contains n text) text) needles.
build root work name ok needles = outcome root work ["{root}/fpr","build","{root}/tests/cases/{name}","-o","{work}/probe"] ok needles.
judged root work name manifest ok needles = outcome root work ["{root}/fpr","build","{root}/tests/cases/{name}","--manifest={root}/tests/manifests/{manifest}","-o","{work}/probe"] ok needles.
scratchLines : unsafe List String -> Bool.
scratchLines ls = case ls of
  a :: b :: c :: rest -> if String.startsWith "  scratch" a and String.contains "work  <= " a and String.trim b == "alloc <= ω(?len) + 72 bytes"
      and String.trim c == "live  <= ω(?len) + 24·(max(0, ω(?)) + 1) + 88 bytes" then True else scratchLines (b :: c :: rest)
| _ -> False.
stampMs u = ProcessResult code out err = H.call ["date","+%s%N"] [] 5000; parseInt (String.trim out) / 1000000.
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-cost"; dir = "{root}/tests/cases";
  r1 = cost root work "{root}/tests/measure.fpr";
  _ = expect "fact work" (workOf r1 "fact") "5·(max(0, n) + 1)" >>
      expect "lsum work" (workOf r1 "lsum") "6·(len l + 1)" >>
      expect "sumTo work" (workOf r1 "sumTo") "6·(max(0, (-1)·i + lim) + 1)" >>
      expect "fact alloc" (allocOf r1 "fact") "0";
  r2 = cost root work "{dir}/measure_mutual_ok.fpr";
  _ = expect "ping work" (workOf r2 "ping") "5·(max(0, n) + 1)" >>
      expect "pong work" (workOf r2 "pong") "5·(max(0, n) + 1)";
  r3 = cost root work "{dir}/cost_ho.fpr";
  _ = expect "apply work" (workOf r3 "apply") "work f + 1" >>
      expect "twice work" (workOf r3 "twice") "2·work f + 2" >>
      expect "useIt work" (workOf r3 "useIt") "11" >>
      expect "mk alloc" (allocOf r3 "mk") "24" >>
      has r3 "opaque: print" >>
      build root work "bound_ok.fpr" True [] >>
      build root work "bound_signed_unsafe.fpr" False ["UNPROVED", "signed input domain"] >>
      build root work "bound_caller.fpr" True [] >>
      build root work "bound_over.fpr" False ["OVER (max(0, n): derived 5, declared 4)"] >>
      build root work "bound_unused_over.fpr" False ["OVER (max(0, n): derived 5, declared 4)"] >>
      build root work "bound_free_name.fpr" False ["the bound names `omega`, which is not a parameter of count"] >>
      build root work "bound_unproved.fpr" False ["UNPROVED (opaque: print)"];
  r4 = cost root work "{dir}/bound_caller.fpr";
  _ = expect "g work (inc's declared 10)" (workOf r4 "g") "12" >>
      has r4 "inc: declared work <= 10   derived 1   {small "inc +"}" >>
      has (cost root work "{dir}/bound_ok.fpr") "count: declared work <= 5·max(0, n) + 5   derived 5·(max(0, n) + 1)   {small "count +, count -"}" >>
      has (cost root work "{dir}/bound_pipeline.fpr") "total: declared work <= 23·len xs + 27   derived 9·len xs + 14·(len xs + 1) + 13   {small "double *, sum +"}";
  old = "{work}/bound-pipeline-19.fpr";
  _ = H.writeFile old (unwrap (Utf8.encode (String.replace "23 * len xs + 27" "19 * len xs + 27" (readPath "{dir}/bound_pipeline.fpr")))) >>
      outcome root work ["{root}/fpr","build",old,"-o","{work}/probe"] False ["OVER (len xs: derived 23, declared 19)"];
  r5 = cost root work "{dir}/bound_pipeline_direct.fpr";
  _ = expect "total work" (workOf r5 "total") "16·(len xs + 1) + 6" >>
      expect "main work" (workOf r5 "main") "ω(print) + 257" >>
      has r5 "total: declared work <= 16·len xs + 22   derived 16·(len xs + 1) + 6   {small "double *, sum +"}";
  _ = judged root work "bound_pipeline_direct.fpr" "host.fprt" True ["target host-test:", "1.3 ns/op, a placeholder: times are estimates", "main       work 2257 ops → 2.93 µs   ESTIMATE (placeholder ns_per_op) within budget 5 µs, while every Int stays small (unbounded Int: double *, sum +)", "total      work <= 16·(len xs + 1) + 6   (parametric; × 1.3 ns)"];
  _ = judged root work "bound_pipeline_direct.fpr" "host-tight.fprt" False ["main       work 2257 ops → 2.93 µs   OVER budget 1 µs"] >>
      build root work "bound_coef.fpr" False ["a named coefficient needs a target manifest"] >>
      judged root work "bound_coef.fpr" "host.fprt" True ["count: declared work <= 5·max(0, n) + 5   derived 5·(max(0, n) + 1)   {small "count +, count -"}"] >>
      judged root work "bound_coef.fpr" "host-omega4.fprt" False ["OVER (max(0, n): derived 5, declared 4)"];
  bad = "{work}/bad-manifest.fprt";
  _ = H.writeFile bad (unwrap (Utf8.encode "name x\nns_per_op fast\n")) >>
      outcome root work ["{root}/fpr","build","{dir}/bound_ok.fpr","--manifest={bad}","-o","{work}/probe"] False ["not a number: fast"];
  r6 = cost root work "{dir}/live_bounds.fpr";
  _ = has r6 "build: declared live <= 24·max(0, n) + 24   derived 24·(max(0, n) + 1)   {small "build -"}" >>
      must "scratch work/alloc/live lines (two-argument closure reserves 48 bytes)" (scratchLines (String.lines r6)) r6;
  r7 = cost root work "{root}/tests/base/loopwith.fpr";
  _ = must "run work charges ω(loop:Sys.loopWith)" (String.contains "ω(loop:Sys.loopWith)" (workOf r7 "run")) r7;
  _ = has r7 "per scoped step: work <= ω(diffc) + ω(draw) + ω(junk) + ω(lenL) + 23, alloc <= ω(diffc) + ω(junk) + 96 bytes"; # draw writes its vector in place
  r8 = cost root work "{root}/tests/base/loopstate.fpr";
  _ = must "run work charges ω(loop:Sys.loop)" (String.contains "ω(loop:Sys.loop)" (workOf r8 "run")) r8 >>
      has r8 "per scoped step: work <=";
  t0 = stampMs Unit;
  r9 = cost root work "{root}/examples/todo.fpr";
  ms = stampMs Unit - t0;
  _ = must "todo cost report took {ms} ms (limit 60 s)" (ms < 60000) "" >>
      must "updateWith work starts with max(" (String.startsWith "max(" (workOf r9 "updateWith")) r9 >>
      must "view work keeps ω(?len)·(" (String.contains "ω(?len)·(" (workOf r9 "view")) r9 >>
      must "view work has no varying-recursive-parameter term" (not (String.contains "varying-recursive-parameter:" (workOf r9 "view"))) r9 >>
      expect "dropGo work" (workOf r9 "dropGo") "(max(0, k) + 1)·(len s + 15)";
  # it calls dropGo at its own argument's length
  _ = expect "dropLastChar work" (workOf r9 "dropLastChar") "(len s + 1)·(len s + 15) + 2" >>
      must "todo report keeps ω(?len) and ω(str)" (String.contains "ω(?len)" r9 and String.contains "ω(str)" r9) r9;
  print "Cost: measured, mutual and higher-order recursion compose; declared bounds and manifest judgements (2.93 µs within 5 µs, over 1 µs), scoped live/loop costs and the Todo report ({ms / 1000} s) PASS".
>! main Unit.
