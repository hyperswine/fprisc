# A local function that calls itself runs the same in a session as in a script
# (v1.0 semantics §6). A script is lowered from its checked program; the REPL
# and `# sol:notypes` lower the source as it stands (Frontend.Desugar.liftProg).
H = use "helpers".
program = String.join "\n" ["unsafe program.",
  "go n = n * 100.",
  "e = 5.",
  "named k = go n = if n > k then n else go (n + 1); go 0.",
  "> print \"named \{named 3} \{go 2}\".",
  "lambda k = go = fn n -> if n > k then n else go (n + 1); go 0.",
  "> print \"lambda \{lambda 3}\".",
  "nested k = go n = (go i = if i > k then i + n else go (i + 1); go n); go 1.",
  "> print \"nested \{nested 3}\".",
  "rebound k = go n = (top = k; k = n + 10; if n > top then k else go (n + 1)); go 0.",
  "> print \"rebound \{rebound 3}\".",
  "callback k = go n = if n == 0 then [k] else List.append (List.map (fn i -> i + n) (go (n - 1))) [n]; go 3.",
  "> print \"callback \{callback 5}\".",
  "partial k = go a b = if a == 0 then b + k else (h = go (a - 1); h (b + 1)); go 4 0.",
  "> print \"partial \{partial 5}\".",
  "chosen k = up = if k > 0 then (fn n -> if n == 0 then k else 1 + up (n - 1)) else (fn n -> n); up 4.",
  "> print \"chosen \{chosen 3} \{chosen 0}\".",
  "earlier k = go = if k == 0 then (fn n -> go n + 1) else (fn n -> n); go 4.",
  "> print \"earlier \{earlier 0} \{earlier 1}\".",
  "value u = e = e + u; e = e * 2; e.",
  "> print \"value \{value 1}\".",
  "> print \"statement \{(go n = if n > 6 then n else go (n + 1); go 0)}\".",
  "deep k = go n = if n == k then n else go (n + 1); go 0.",
  "> print \"deep \{deep 200000}\".", ""].
want = String.join "\n" ["named 4 200","lambda 4","nested 5","rebound 14","callback [11, 6, 5, 3]","partial 9",
  "chosen 7 4","earlier 401 4","value 12","statement 7","deep 200000"].
sol root work name argv input = unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr","sol"] argv) work
  [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("SOL_STATE_DIR","{work}/state-{name}")] input 120000)).
same name result = ProcessResult code out err = result;
  if code == 0 and String.trim out == want then print "PASS {name}" else error "sol-session-functions: {name} exit {code}\n--- want\n{want}\n--- got\n{out}{err}".
>! root = H.root Unit; work = tempDir "fpr-sol-session";
  _ = H.writeFile "{work}/script.sol" (unwrap (Utf8.encode program));
  _ = H.writeFile "{work}/untyped.sol" (unwrap (Utf8.encode "# sol:notypes\n{program}"));
  _ = same "script" (sol root work "script" ["script.sol"] "");
  _ = same "untyped" (sol root work "untyped" ["untyped.sol"] "");
  _ = same "session" (sol root work "session" ["--repl"] program);
  print "sol session functions: PASS".
