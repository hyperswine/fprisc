# Intent: a session is held to what a script is held to, in what runs and in what is
# refused. A local function that calls itself runs the same in a session as in a script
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
# A session also refuses what a script does (§10): a linear value used twice, by
# way of a definition from an earlier line and inside a statement, one that is
# compared, one kept as a statement's result, one that a type of the session holds in
# a field, and the elements of a vector that is freed. It goes on, and knows an
# earlier line's definition from a function that has none.
linear = String.join "\n" ["Box = Type 1 (Box Int).",
  "unbox w = case w of Box n -> n.",
  "pairs xs = List.map (fn x -> (x, x)) xs.",
  "sum2 ps = List.map (fn p -> (a, b) = p; unbox a + unbox b) ps.",
  "> print (sum2 (pairs [Box 1])).",
  "later u = sum2 (pairs [Box u]).",
  "> print ((fn w -> unbox w + unbox w) (Box 1)).",
  "> print (put w = unbox w + unbox w; put (Box 1)).",
  "> print (Box 1 == Box 2).",
  "v = > Vector.Lin.fromList [1, 2, 3].",
  "held k = w = Box k; fn n -> unbox w + n.",
  "f = > held 7.",
  "mk = > held.",
  "fresh = Box 5.",
  "Kept = Type (Kept Box Int).",
  "spend k = case k of Kept w n -> unbox w + n.",
  "> print ((fn k -> spend k + spend k) (Kept (Box 1) 2)).",
  "rows = Vector.Lin.fromList [Vector.Lin.fromList [1, 2]].",
  "> print (Vector.Lin.free rows).",
  "> print \"kept \{spend (Kept (Box 1) 2)\} \{List.map Vector.Lin.toList (Vector.Lin.toList rows)\}\".",
  "> print \"each \{unbox fresh + unbox fresh\} \{mk 1 2 + mk 3 4\}\".",
  "> print \"once \{(fn w -> unbox w) (Box 3)\} \{List.map (fn w -> unbox w) [Box 4]\}\".", ""].
refuses n (ProcessResult code out err) = refused = String.words (out + err) |> List.filter (fn w -> w == "LINEARITY:") |> List.len;
  if refused == n and String.contains "kept 3 [[1, 2]]\neach 10 10\nonce 3 [4]" out then print "PASS refusals" else error "sol-session-functions: {refused} lines refused of {n}, exit {code}\n{out}{err}".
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
  _ = refuses 9 (sol root work "linear" ["--repl"] linear);
  print "sol session functions: PASS".
