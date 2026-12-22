# Run from the repository root: fpr sol tools/neomath/conformance.sol
# Fixtures, the live specification, layout, source positions and the CLI. Exits 1 on a failure.
Y = use "syntax".
X = use "latex".
J = use "std/jsondoc".
S = use "std/string".
Test = use "std/test".

standard = Y.parseSource Y.Standard.
plain = X.Style True X.Arrow.
accepted result = case result of Ok _ -> True | Err _ -> False.
# "line:col" of a diagnostic, or of a node
place span = case span of Y.Span line col _ _ -> "{line}:{col}".
failure result = case result of Err (Y.Diagnostic code span message _) -> "{code} {place span} {message}" | Ok _ -> "accepted".
rejects label source prefix word = why = failure (standard source);
  Test.that label (S.startsWith prefix why and S.contains word why).
shapes result = case result of Ok nodes -> "[{String.join "," (List.map Y.shape nodes)}]" | Err why -> Y.formatDiagnostic "" why.
only result = case result of Ok (node :: _) -> node | _ -> error "neomath conformance: expected an accepted source".
content fence = case fence of Y.Fence _ lines -> lines.
opening fence = case fence of Y.Fence line _ -> line.
child index node = case List.drop index (Y.nodeArgs node) of found :: _ -> found | [] -> error "neomath conformance: missing child {index}".

# ---- fixtures/*.json: every field a case has is a check of its own --------------
textField key fixture = case J.get key fixture of Ok (J.JStr text) -> [text] | _ -> [].
fixtureChecks file fixture =
  label = "{file} {String.join "" (textField "name" fixture)}";
  source = String.join "" (textField "source" fixture);
  result = standard source;
  drawn field style = List.map (fn want -> Test.equalString "{label} {field}" want (X.render style (only result))) (textField field fixture);
  case J.get "error" fixture of
      Ok (J.JArr [J.JStr code, J.JNum line, J.JNum col, J.JStr word]) -> [rejects label source "{code} {line}:{col} " word]
    | Ok _ -> [Test.that "{label}: a malformed error field" False]
    | Err _ -> if not (accepted result) then [Test.equalString label "accepted" (failure result)] else List.concat [
        [Test.that label True],
        (case J.get "ast" fixture of Ok tree -> [Test.equalString "{label} ast" (J.render tree) (shapes result)] | Err _ -> []),
        drawn "latex" plain,
        drawn "bold" (X.Style True X.Bold),
        drawn "overline" (X.Style True X.Overline),
        drawn "slash" (X.Style False X.Arrow)].
fixtures here file = case unwrap (J.parse (readPath "{here}/fixtures/{file}.json")) of
    J.JArr cases -> List.concat (List.map (fixtureChecks file) cases)
  | _ -> [Test.that "{file}.json is a list" False].

# ---- the live specification -------------------------------------------------------
after mark text = case S.split mark text of _ :: rest -> S.join mark rest | [] -> "".
before mark text = case S.split mark text of first :: _ -> first | [] -> "".

specification spec =
  (fences, errors) = Y.extractFences spec;
  fenceChecks = List.map (fn fence -> Test.that "specification fence at line {opening fence}" (accepted (Y.parseLines Y.Standard (content fence)))) fences;
  # The illustrative inner example is tested deliberately, not extracted by default.
  (inner, innerErrors) = Y.extractFences (before "\n````" (after "````markdown\n" spec));
  List.concat [fenceChecks, tableChecks spec, [
    Test.equalInt "specification fences are closed" 0 (List.len errors),
    Test.that "specification has its fences" (List.len fences >= 36),
    Test.that "the original inline example has no period" (S.contains "`assume n > 0`." spec),
    Test.equalInt "embedded Markdown example has one fence" 1 (List.len inner),
    Test.that "embedded Markdown example parses" (innerErrors == [] and List.all (fn fence -> accepted (Y.parseLines Y.Standard (content fence))) inner)]].

# The document's §11.1 examples, including prose-described layout.
tableChecks spec =
  section = before "### 11.2" (after "### 11.1 Required syntax checks" spec);
  rows = List.drop 2 (List.filter (S.startsWith "|") (S.lines section));
  Test.equalInt "§11.1 rows" 20 (List.len rows) :: List.map tableCheck rows.
tableCheck row =
  cells = List.map S.trim (S.split "|" row);
  input = child1 1 cells;
  quoted = before "`" (after "`" input);
  source = if input == "Leading tab in indentation" then "\tx"
    else if S.contains "followed by an indented" input then quoted + "\n  x = 2" else quoted;
  Test.equal "§11.1 {input}" (S.startsWith "Accept" (child1 2 cells)) (source != "" and accepted (standard source)).
child1 index cells = case List.drop index cells of cell :: _ -> cell | [] -> "".

# ---- fences, layout and source positions --------------------------------------------
fenceDocument = String.join "\n" ["Prose.", "````markdown", "```neomath", "2 x", "```", "````", "```python", "```neomath", "```",
  "  ~~~neomath example", "  assume n > 0", "    x = 1", "  ~~~~", "```neomath", "x = 3", "`````", "```NEOMATH", "2 x", "```", ""].

layout Unit =
  (blocks, errors) = Y.extractFences fenceDocument;
  first = case blocks of fence :: _ -> content fence | [] -> [];
  scoped = only (Y.parseLines Y.Standard first |> mapOk (fn got -> (nodes, _) = got; nodes));
  (open, unclosed) = Y.extractFences "intro\n  ```neomath\nx = 1\n~~~\n";
  (dotted, _) = Y.extractFences "intro\n  ```neomath\n  x = 1.\n  ```\n";
  located = case List.map (fn fence -> Y.parseLines Y.Standard (content fence)) dotted of [Err why] -> why | _ -> error "neomath conformance: expected one rejected fence";
  (noted, _) = Y.extractFences "  ```neomath\n  # note\n  x=1 # after\n  ```";
  (nodes, comments) = case List.map (fn fence -> Y.parseLines Y.Standard (content fence)) noted of [Ok got] -> got | _ -> error "neomath conformance: expected one accepted fence";
  scopes = "assume p\n  given x : Real\n    diff wrt x\n      f' = 1\n  y = 3\nz = 4";
  [ Test.equal "all fences are tracked, NeoMath ones kept" ([10,14], 0) (List.map opening blocks, List.len errors),
    Test.equal "fence indentation is stripped" ["assume n > 0","  x = 1"] (List.map (fn line -> case line of Y.SourceLine text _ _ -> text) first),
    Test.equal "positions map to the document" ("11:3","12:5") (place (Y.nodeSpan scoped), place (Y.nodeSpan (child 1 scoped))),
    Test.equal "an unclosed fence is one error" (0, ["NM001 2:3 I found an unclosed NeoMath fence."]) (List.len open, List.map (fn why -> failure (Err why)) unclosed),
    Test.equalString "a diagnostic names its place in the document"
      "doc.md:3:8: error NM001: A period is not a statement terminator; dots belong inside numbers or qualified names. Help: Remove the period, or complete the number or qualified name."
      (Y.formatDiagnostic "doc.md" located),
    Test.equal "a diagnostic's end is exclusive" 9 (case located of Y.Diagnostic _ (Y.Span _ _ _ end) _ _ -> end),
    Test.equal "comments keep their text and place" [("# note","2:3"),("# after","3:7")] (List.map (fn token -> case token of Y.Token _ text span -> (text, place span)) comments),
    Test.equal "comments are not statements" ["3:3"] (List.map (fn node -> place (Y.nodeSpan node)) nodes),
    Test.equal "columns count characters" "NM001 1:5 I do not recognize 'é'." (failure (standard "x + é")),
    Test.equalString "scopes nest"
      "[[\"assume\",[\"name\",\"p\"],[\"given\",[\"declaration\",[\"name\",\"x\"],[\"name\",\"Real\"]],[\"diff\",[\"name\",\"x\"],[\"relation\",[\"prime\",[\"name\",\"f\"]],\"=\",[\"number\",\"1\"]]]],[\"relation\",[\"name\",\"y\"],\"=\",[\"number\",\"3\"]]],[\"relation\",[\"name\",\"z\"],\"=\",[\"number\",\"4\"]]]"
      (shapes (standard scopes)),
    rejects "a period does not end an assumption" "assume n > 0." "NM001 1:13 " "period",
    Test.equalString "draft not binds to its operand" "[[\"relation\",[\"unary\",\"not\",[\"name\",\"x\"]],\"in\",[\"name\",\"S\"]]]" (shapes (Y.parseSource Y.DraftNot "not x in S")),
    # The old explicit-parentheses spelling stays valid in both modes.
    Test.equalString "not (...) reads the same in both profiles" (shapes (standard "not (x in S)")) (shapes (Y.parseSource Y.DraftNot "not (x in S)")),
    Test.equalString "a scoped block renders"
      "\\begin\{aligned\}\n&\\text\{diff wrt \}x \\\\\n&\\quad f'=D_\{2\}\\left(f, x\\right) \\\\\n&\\vec\{p\}_\{1\}=\\vec\{v\}\\cdot 2\n\\end\{aligned\}"
      (case standard "diff wrt x\n  f'=D2(f,x)\nvec(p_1)=vec(v)*2" of Ok parsed -> X.block plain parsed | Err why -> Y.formatDiagnostic "" why)].

# ---- crash smoke test, not a grammar oracle or proof of completeness -------------------
alphabet = ["x","1","unit","vec","not","in","assume","(",")","[","]","\{","\}","_",".","..","^",":","=",",",";","\n"," ","\t","+","*","'","->"].
next seed = (seed * 1103515245 + 12345) % 2147483648.
pick seed = String.join "" (List.take 1 (List.drop (seed / 65536 % List.len alphabet) alphabet)).
# a source of 1 to 29 tokens, and the seed after it
randomSource seed =
  first = next seed;
  count = first / 65536 % 29 + 1;
  List.fold (fn acc _ -> (text, state) = acc; (text + pick state, next state)) ("", next first) (List.range 1 count).
smoke count =
  (good, _) = List.fold (fn acc _ -> (good, seed) = acc; (source, after) = randomSource seed;
    (if accepted (standard source) then good + 1 else good, after)) (0, 130) (List.range 1 count);
  [Test.that "{count} random token strings: {good} accepted, the rest diagnosed" (good > 0 and good < count)].

# ---- the command line -----------------------------------------------------------------
command fpr here arguments =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ([fpr,"sol","{here}/neomath.sol"] + arguments) "" [] "" 60000));
  (code, out, err).
save path text = unwrap (case Stream.openWrite path 65536 of
    Err why -> Err "{why}"
  | Ok writer -> (result, rest) = Stream.writeChunk (unwrap (Utf8.encode text)) writer; _ = unwrap (Stream.closeWrite rest); result).
commandLine here fpr =
  folder = tempDir "neomath";
  run = command fpr here;
  _ = save "{folder}/bold.md" "<!-- neomath: vectors=bold -->\n# Using boldface vectors and matrices\n```neomath\nvec(v)=mat(A)*vec(p_1)\n```\n";
  _ = save "{folder}/bad.md" "```neomath\n1.\n```\n\n```neomath\n2 x\n```";
  _ = save "{folder}/good.md" "```neomath\n1 = 2\nunknown(x)\n```";
  _ = save "{folder}/odd.md" "<!-- neomath: vectors=wavy -->\n";
  (boldCode, boldOut, _) = run ["render","{folder}/bold.md"];
  (arrowCode, arrowOut, _) = run ["render","{folder}/bold.md","--vector-style","arrow"];
  (badCode, _, badErr) = run ["check","{folder}/bad.md"];
  (goodCode, goodOut, _) = run ["check","{folder}/good.md"];
  (callCode, callOut, _) = run ["render","{folder}/good.md"];
  (missingCode, _, _) = run ["check","{folder}/missing.md"];
  (oddCode, _, oddErr) = run ["render","{folder}/odd.md"];
  (optionCode, _, _) = run ["check","{folder}/good.md","--unknown"];
  [ Test.that "cli: a document chooses its vectors" (boldCode == 0 and S.contains "\\mathbf\{v\}=\\mathbf\{A\}\\cdot \\mathbf\{p\}_\{1\}" boldOut),
    Test.that "cli: --vector-style overrides the document" (arrowCode == 0 and S.contains "\\vec\{v\}=\\mathbf\{A\}\\cdot \\vec\{p\}_\{1\}" arrowOut),
    Test.that "cli: one error per failed fence" (badCode == 1 and S.contains ":2:2: error NM001" badErr and S.contains ":6:3: error NM001" badErr),
    Test.that "cli: meaning is not checked" (goodCode == 0 and S.contains "1 block(s) checked" goodOut),
    Test.that "cli: functions are italic" (callCode == 0 and S.contains "\\mathit\{unknown\}" callOut),
    Test.that "cli: an unknown document style is an error" (oddCode == 2 and S.contains "wavy" oddErr),
    Test.equal "cli: a missing file and an unknown option exit 2" (2, 2) (missingCode, optionCode)].

>! here = "tools/neomath";
   Script.exit (Test.run (List.concat [
     List.concat (List.map (fixtures here) ["ast","latex","syntax"]),
     specification (readPath "docs/2026-12-17-NEOMATH.md"),
     layout Unit,
     smoke 2000,
     commandLine here "./fpr"])).
