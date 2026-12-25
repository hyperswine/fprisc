# Source selectors, retained checked decisions and interpreter-only sampling.
H = use "helpers".
writeSource path text = unwrap (H.writeFile path (unwrap (Utf8.encode text))).
expect yes why = if yes then Unit else error why.
contains text part = expect (String.contains part text) "missing {part} in {text}".
invoke root work args extra ok =
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ("{root}/fpr" :: args) (List.append extra env) 180000;
  _ = expect ((code == 0) == ok) "exit {code} {args} {err}";
  (out,err).
native root work source flags ok =
  dir = tempDir "fpr-trace-asm"; asm = "{dir}/out.s";
  args = List.concat [["compile","--system=posix","--target=a64mac"],flags,[source,asm]];
  (_,err) = invoke root work args [] ok;
  (err,if ok then readPath asm else "").
# Check the actual caller and main bodies separately from generated wrappers.
hasGuard name code =
  start = String.indexOf "# fn {name} (" code;
  rest = String.slice code (start + 1) (String.len code);
  stop = String.indexOf "# fn " rest;
  start >= 0 and String.contains "_fpr_prim_fn_error" (if stop < 0 then rest else String.slice rest 0 stop).
guards root work =
  before = "{work}/before.fpr"; after = "{work}/after.fpr";
  prefix = "guarded : (n : Int | n > 0) -> Int .\nguarded n = n + 1.\n";
  body = "caller n = guarded n.\nmain = print (caller (listLen [1])).\n";
  _ = writeSource before "{prefix}{body}";
  _ = writeSource after "{prefix}caller : (n : Int | n > 0) -> Int .\n{body}";
  flags = ["--no-inline","--trace-fn=caller"];
  (first,a) = native root work before flags True;
  (second,b) = native root work after flags True;
  _ = contains first "caller -> guarded requires (n > 0): runtime check inserted";
  _ = contains second "caller -> guarded requires (n > 0): discharged statically";
  _ = contains second "main -> caller requires";
  expect (hasGuard "caller" a and not (hasGuard "caller" b) and hasGuard "main" b and not (hasGuard "main" a)) "guard did not move to main".
main : unsafe Unit -> Unit.
main u =
  root = H.root Unit; work = tempDir "fpr-decisions";
  _ = guards root work;
  fixture = "{work}/root.fpr";
  _ = writeSource "{work}/alpha.fpr" "choose x = x + 1.\n";
  _ = writeSource "{work}/beta.fpr" "choose x = x + 2.\n";
  _ = writeSource fixture "A = use \"alpha\".\nB = use \"beta\".\napplyOnce f n = f n.\nvia f n = applyOnce f n.\nratio a n = a / n.\nbounded : Int -> (n : Int | n != 0) -> Int .\nbounded a n = a / n.\nmain = print (via A.choose 3 + applyOnce B.choose 2 + ratio 9 3 + bounded 10 5).\n";
  # the checker's notes are diagnostics too (semantics N2): --quiet leaves the trace alone on stderr
  run flags = native root work fixture ("--quiet" :: flags);
  (quiet,plain) = run [] True;
  (trace,traced) = run ["--trace-fn","applyOnce"] True;
  (again,_) = run ["--trace-fn=applyOnce"] True;
  _ = expect (plain == traced and trace == again and quiet == "") "unstable trace or changed assembly";
  _ = contains trace "callback specialization attempt for `applyOnce`: applied";
  _ = contains trace "no known callback argument";
  (ambiguous,_) = run ["--trace-fn=choose"] False;
  _ = contains ambiguous "ambiguous choose";
  _ = contains ambiguous "A.choose"; _ = contains ambiguous "B.choose";
  (selected,_) = run ["--trace-fn=A.choose"] True;
  _ = contains selected "inline attempt"; _ = contains selected "applied";
  (kept,_) = run ["--trace-fn=ratio"] True;
  (proved,_) = run ["--trace-fn=bounded"] True;
  _ = contains kept "runtime trap (builtin)";
  _ = contains proved "bounded -> (/) requires (n != 0): discharged statically";
  _ = contains proved "main -> bounded";
  (products,code) = native root work "{root}/tests/bench/unbox/pair_ret.fpr" ["--trace-fn=sumcount"] True;
  _ = contains products "consumes 2 register fields";
  _ = contains products "product materialized in checked Core";
  _ = contains code "# fn $worker.ret2.sumcount ";
  script = "{work}/calls.sol";
  _ = writeSource script "square n = n * n.\n> print [square 4, square 4, square 4, square 5, square 5].\n";
  debug = invoke root work ["sol",script];
  (out,normal) = debug [] True;
  (observed,log) = debug [("SOL_DEBUG_FN","square"),("SOL_DEBUG_STUCK","3")] True;
  _ = expect (out == observed and normal == "" and not (String.contains "#2]" log)) "unexpected on-change output {log}";
  _ = contains log "#3] possibly stuck"; _ = contains log "#4] args=[5] result=[25]";
  (_,invalid) = debug [("SOL_DEBUG_FN","square"),("SOL_DEBUG_SAMPLE","0")] False;
  _ = contains invalid "positive integer";
  _ = writeSource "{work}/tail.sol" "down : unsafe Int -> Int.\ndown n = if n == 0 then 0 else down (n - 1).\n> print (down 100000).\n";
  (zero,samples) = invoke root work ["sol","{work}/tail.sol"] [("SOL_DEBUG_FN","down"),("SOL_DEBUG_SAMPLE","50000")] True;
  _ = contains samples "#50000] args=[50001]"; _ = contains samples "#100000] args=[1]";
  _ = expect (String.trim zero == "0" and List.len (String.lines (String.trim samples)) == 2) "tail sampling {samples}";
  print "decision trace and sampled debugging PASS".
>! main Unit.
