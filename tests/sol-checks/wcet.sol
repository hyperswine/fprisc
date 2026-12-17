# `fpr wcet` (docs/2026-12-12-FPR-WCET.md): which functions get a bound, under
# which assumptions, which get none and why, and the exit status that says so.
# No cycle count is pinned: they change with the compiler and the runtime.
# tests/wcet/board.sol holds them against the board model.
H = use "helpers".
J = use "std/jsondoc".
L = use "std/list".

# verdict, the assumptions or a part of the reason, and the loop's turns
expected : List (String, String, List String, String) .
expected =
  [("bounded","bounded",[],""),
   ("sumTo","conditional",["small-ints","no-trap"],""),
   ("sumAll","conditional",["small-ints"],"max(0, n)"),
   ("thirds","conditional",["small-ints"],"max(0, floor(n / 3) + 1)"),
   ("between","conditional",["small-ints"],"max(0, floor((hi - i - 1) / 2) + 1)"),
   ("callsSumTo","conditional",["small-ints","no-trap"],""),
   ("callsSumAll","unbounded",["depends on its argument"],""),
   ("collatz","unbounded",["no verified measure"],""),
   ("rows","conditional",["small-ints","no-trap"],"max(0, n)"),
   ("fact","unbounded",["recursion through"],""),
   ("same","conditional",["small-ints"],""),
   ("quot","conditional",["small-ints","no-trap"],""),
   ("wide","unbounded",["literal outside the small range"],""),
   ("refuses","conditional",["small-ints","no-trap"],""),
   ("listed","unbounded",["reached through"],""),
   ("positive","conditional",["small-ints"],"")].

word : String -> J.Json -> String .
word k j = case J.get k j of Ok v -> unwrap (J.text v) | Err _ -> "".
names f = case J.get "assumes" f of Ok xs -> List.map (word "name") (unwrap (J.items xs)) | Err _ -> [].
same f (_, verdict, why, turns) =
  word "verdict" f == verdict and word "turns" f == turns
    and (if verdict == "unbounded" then List.all (fn w -> String.contains w (word "reason" f)) why else names f == why).

wcet root work argv = ProcessResult code out err = H.call (["{root}/fpr","wcet"] + argv) [("FPR_HOME",root)] 300000; (code, out + err).
expect what ok out = if ok then Unit else error "wcet: {what}:\n{out}".

>! root = H.root Unit; work = tempDir "fpr-wcet"; good = "{root}/tests/wcet/manifests/rv32imac-54mhz.json";
  manifest = "--target-manifest={good}"; prog = "{root}/tests/wcet/programs/verdicts.fpr";
  (code, out) = wcet root work [manifest,"--json={work}/report.json","--at=thirds:n=9",prog];
  _ = expect "the report runs, and exits 4 for its unbounded functions" (code == 4) out;
  report = unwrap (J.parse (readPath "{work}/report.json"));
  got = unwrap (J.items (unwrap (J.get "functions" report)));
  wrong = List.filter (fn e -> case e of (name, _, _, _) ->
    (case List.filter (fn f -> word "name" f == name) got of [f] -> not (same f e) | _ -> True)) expected;
  _ = expect "verdicts of {List.map (fn e -> case e of (name, _, _, _) -> name) wrong}" (wrong == [] and L.length got == L.length expected) out;
  # the status is the weakest answer's
  (s0, o0) = wcet root work [manifest,"--function=bounded",prog];
  _ = expect "an unconditional bound exits 0" (s0 == 0 and String.contains "1 bounded, 0 conditional, 0 UNBOUNDED" o0) o0;
  (s3, o3) = wcet root work [manifest,"--function=bounded,same",prog];
  _ = expect "a conditional bound exits 3 and names what it needs" (s3 == 3 and String.contains "[if small-ints]" o3) o3;
  # what cannot be answered is refused
  (a1, b1) = wcet root work [manifest,"--at=sumAll:m=3",prog];
  _ = expect "a parameter that is not there" (a1 == 1 and String.contains "no parameter m" b1) b1;
  (a2, b2) = wcet root work [manifest,"--at=collatz:n=3",prog];
  _ = expect "no number for an unbounded function" (a2 == 1 and String.contains "has no bound" b2) b2;
  (a3, b3) = wcet root work [prog];
  _ = expect "a missing manifest" (a3 == 1 and String.contains "--target-manifest" b3) b3;
  _ = H.writeFile "{work}/cheap.json" (unwrap (Utf8.encode (String.replace "\"aligned_32\": 11," "\"aligned_32\": 10," (readPath good))));
  (a4, b4) = wcet root work ["--target-manifest={work}/cheap.json",prog];
  _ = expect "a manifest that contradicts itself" (a4 == 1 and String.contains "where the cycle model gives" b4) b4;
  print "wcet: {L.length expected} verdicts, exit statuses and refusals: PASS".
