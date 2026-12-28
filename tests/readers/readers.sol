# Intent: the reader study of compiler messages, assurance stage A4
# (docs/2026-12-25-READER-STUDY.md; proposal docs/2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md §6-7).
# A small language model stands in for a reader. It is shown a program the
# compiler refuses, with or without the compiler's own message, and asked for
# the line, the cause and the repaired program. What the message adds is the
# difference between the two. The numbers are evidence for whoever words the
# messages; they pass or fail nothing.
#
#   sol tests/readers/readers.sol selftest      the push check: no network
#   sol tests/readers/readers.sol prepare OUT   write every prompt under OUT
#   sol tests/readers/readers.sol run OUT       ask the model (needs the key)
#   sol tests/readers/readers.sol score OUT     mark the answers, print the table
#
# Rules this file keeps:
#  - the message shown is the one this compiler prints for that file, run here,
#    never a message written by hand;
#  - a model's program is only ever checked (`fpr check`), never run;
#  - each prompt is its own request: no answer, category or earlier failure is
#    shown, and nothing but the case's text and the overview is sent;
#  - the key is read from the environment and is never printed or written;
#  - a request that fails is a missing answer, not a wrong one, and the table
#    says how many are missing.
H = use "../sol-checks/helpers".
J = use "std/jsondoc".
Ht = use "sol/lib/http".
S = use "std/string".

# ---- the cases -----------------------------------------------------------------
rows path = List.map (String.split 9) (List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines (readPath path))).
words text = List.filter (fn w -> w != "" and w != "-") (List.map String.trim (String.split 44 text)).
# (name, family, split, lines, cause words, forbidden words)
cases dir = List.concat (List.map (fn row -> case row of
    name :: family :: split :: lines :: cause :: nots :: _ -> [(name, family, split, List.map parseInt (words lines), words cause, words nots)]
  | _ -> error "tests/readers/cases.tsv: a row needs six fields: {row}") (rows "{dir}/cases.tsv")).
nameOf c = (name, _, _, _, _, _) = c; name.
variants = ["S", "D"].
contexts = ["C0", "C1"].

# what `fpr check NAME.fpr` says, asked from the cases folder so that the text
# holds no path of this machine
checkIn root folder file work =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["{root}/fpr","check",file] folder [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")] "" 120000));
  (code, String.trim "{out}{err}").

# ---- the prompt (one template; changing it starts a new study) -------------------
prompt variant context overview source message = String.join "\n" (List.concat [
  ["This is a program in a programming language called FP-RISC. The compiler refuses it."],
  if context == "C1" then ["", "About the language:", "", String.trim overview] else [],
  ["", "The program:", "", "```", String.trim source, "```"],
  if variant == "D" then ["", "What the compiler says:", "", "```", message, "```"] else [],
  ["", "Find the mistake and repair it. Change as little as possible. Answer in exactly this form and add nothing else:", "",
   "LINE: <the number of the line that has to change>",
   "CAUSE: <one sentence saying what is wrong>",
   "FIXED:", "```", "<the whole repaired program>", "```", ""]]).

# ---- reading an answer -----------------------------------------------------------
# the number an answer's LINE holds, or -1
lineOf text = case String.split 32 (String.trim text) of
    word :: _ -> (case S.toInt word of Ok n -> n | Err _ -> 0 - 1)
  | [] -> 0 - 1.
after label line = String.trim (String.slice line (String.len label) (String.len line)).
firstWith label ls = case List.filter (String.startsWith label) ls of l :: _ -> after label l | [] -> "".
# the lines between the first pair of fences after FIXED:
# state 0 before FIXED, 1 waiting for the fence, 2 inside, 3 done
programOf ls = (_, kept) = List.fold (fn acc l -> (state, kept) = acc;
    if state == 0 then (if String.startsWith "FIXED" l then 1 else 0, kept)
    else if state == 1 then (if String.startsWith "```" l then 2 else 1, kept)
    else if state == 2 then (if String.startsWith "```" l then (3, kept) else (2, List.append kept [l]))
    else acc) (0, []) ls; kept.
answerOf text = ls = List.map trimRight (String.lines text);
  (lineOf (firstWith "LINE:" ls), firstWith "CAUSE:" ls, programOf ls).
# without the spaces at its end: a mark in front keeps the ones at its start
trimRight s = kept = String.trim "|{s}"; String.slice kept 1 (String.len kept).
codeLines text = List.filter (fn l -> l != "") (List.map trimRight (String.lines text)).

# a file written again replaces the one before (the writer refuses to)
write path text = ProcessResult _ _ _ = H.call ["rm","-f",path] [] 5000; H.writeFile path (unwrap (Utf8.encode text)).

# ---- marking ---------------------------------------------------------------------
added from to = List.len (List.filter (fn l -> not (List.has l from)) to).
bit b = if b then 1 else 0.
# (parsed, line, cause, compiles, small, exact)
mark root work c faulty fixed text =
  (name, _, _, lines, cause, nots) = c;
  (line, sentence, program) = answerOf text;
  parsed = line >= 0 and sentence != "" and program != [];
  said = String.lower sentence;
  causeOk = List.len (List.filter (fn w -> String.contains w said) cause) > 0 and List.len (List.filter (fn w -> String.contains w said) nots) == 0;
  bad = codeLines faulty; good = codeLines fixed; mine = List.filter (fn l -> l != "") program;
  # small: no more new lines than the reference repair has, and no more of the
  # program's own lines gone (one of each at least). Another program that happens to be
  # accepted is not a repair.
  small = program != [] and added bad mine <= (if added bad good == 0 then 1 else added bad good) and added mine bad <= (if added good bad == 0 then 1 else added good bad);
  _ = write "{work}/answer.fpr" "{String.join "\n" program}\n";
  (code, _) = if program == [] then (1, "") else checkIn root work "answer.fpr" work;
  (bit parsed, bit (List.has line lines), bit causeOk, bit (code == 0), bit small, bit (mine == good)).
shown m = (a, b, c, d, e, f) = m; "{a}{b}{c}{d}{e}{f}".

# ---- every case is what it says: refused, and repaired by its reference ----------
validate root dir work = List.concat (List.map (fn c -> name = nameOf c;
    (bad, said) = checkIn root "{dir}/cases" "{name}.fpr" work;
    (good, why) = checkIn root "{dir}/cases" "{name}.fixed.fpr" work;
    (p, l, k, ok, small, exact) = mark root work c (readPath "{dir}/cases/{name}.fpr") (readPath "{dir}/cases/{name}.fixed.fpr") "LINE: 0\nCAUSE: -\nFIXED:\n```\n{readPath "{dir}/cases/{name}.fixed.fpr"}```\n";
    List.concat [
      if bad == 0 then (_ = print "FAIL {name}: the compiler accepts the faulty program"; ["accepted:{name}"]) else [],
      if good != 0 then (_ = print "FAIL {name}: the compiler refuses the reference repair\n{why}"; ["refused:{name}"]) else [],
      if ok == 1 and small == 1 and exact == 1 then [] else (_ = print "FAIL {name}: the reference repair is not marked as a small, exact, accepted repair"; ["reference:{name}"]),
      if String.contains "/Users/" said or String.contains "/home/" said then (_ = print "FAIL {name}: the message holds a path of this machine"; ["path:{name}"]) else []]) (cases dir)).

selftest u = root = H.root Unit; dir = "{root}/tests/readers"; work = tempDir "fpr-readers";
  all = cases dir;
  broken = validate root dir work;
  wrong = List.concat (List.map (fn row -> case row of
      file :: name :: want :: _ -> (case List.filter (fn c -> nameOf c == name) all of
          c :: _ -> got = String.slice (shown (mark root work c (readPath "{dir}/cases/{name}.fpr") (readPath "{dir}/cases/{name}.fixed.fpr") (readPath "{dir}/selftest/{file}"))) 0 5;
            if got == want then [] else (_ = print "FAIL selftest/{file}: marked {got}, want {want} (parsed, line, cause, accepted, small)"; ["mark:{file}"])
        | [] -> error "tests/readers/selftest.tsv: no case {name}")
    | _ -> error "tests/readers/selftest.tsv: a row needs three fields") (rows "{dir}/selftest.tsv"));
  failed = List.append broken wrong;
  if failed == [] then print "readers: {List.len all} cases are refused and repaired by their references; {List.len (rows "{dir}/selftest.tsv")} canned answers marked as expected: PASS" else error "readers: {failed}".

# ---- prepare, run, score ---------------------------------------------------------
mkdir path = ProcessResult code _ err = H.call ["mkdir","-p",path] [] 5000; if code == 0 then Unit else error err.
keys dir = List.concat (List.map (fn c -> List.concat (List.map (fn v -> List.map (fn x -> (c, v, x)) contexts) variants)) (cases dir)).
keyName k = (c, v, x) = k; "{nameOf c}.{v}.{x}".
envOr name fallback = case Env.get name of Ok (EnvText value) -> value | _ -> fallback.
model u = envOr "FPR_READERS_MODEL" "deepseek-flash".
endpoint u = envOr "FPR_READERS_URL" "https://api.deepseek.com/chat/completions".
maxTokens = 1500.

prepare out = root = H.root Unit; dir = "{root}/tests/readers"; work = tempDir "fpr-readers";
  _ = if validate root dir work == [] then Unit else error "readers: the cases are not sound; run selftest";
  _ = mkdir "{out}/prompts"; _ = mkdir "{out}/raw"; _ = mkdir "{out}/answers";
  overview = readPath "{dir}/overview.md";
  _ = List.map (fn k -> (c, v, x) = k; name = nameOf c;
      (_, message) = checkIn root "{dir}/cases" "{name}.fpr" work;
      write "{out}/prompts/{keyName k}.txt" (prompt v x overview (readPath "{dir}/cases/{name}.fpr") message)) (keys dir);
  ProcessResult _ rev _ = H.call ["git","-C",root,"rev-parse","HEAD"] [] 5000;
  _ = write "{out}/manifest.txt" "study: reader study of compiler messages (tests/readers)\ncompiler revision: {String.trim rev} (plus any uncommitted change)\nmodel: {model Unit}\nendpoint: {endpoint Unit}\ndecoding: temperature 0, thinking disabled, max_tokens {maxTokens}, one request a prompt, no system message\nprompts: {List.len (keys dir)} (cases x S/D x C0/C1; S = source only, D = with the compiler's message; C1 adds tests/readers/overview.md)\nprepared at: {timeNow Unit} (seconds since 1970)\n";
  print "readers: {List.len (keys dir)} prompts under {out}/prompts".

body text = unwrap (Utf8.encode (J.render (J.JObj [("model", J.JStr (model Unit)),
  ("messages", J.JArr [J.JObj [("role", J.JStr "user"), ("content", J.JStr text)]]),
  ("temperature", J.JNum 0), ("max_tokens", J.JNum maxTokens), ("stream", J.JBool False),
  ("thinking", J.JObj [("type", J.JStr "disabled")])]))).
# Ok answer text, or Err with the status and no more than the start of the body
request key text = case Http.request (Ht.withDeadline 180000 Ht.defaultOptions) (HttpRequest "POST" (endpoint Unit) [("Authorization", "Bearer {key}"), ("Content-Type", "application/json")] (body text)) of
    Err (HttpError _ _ why) -> Err why
  | Ok (HttpResponse status _ bytes) -> raw = H.text bytes;
      if status != 200 then Err "status {status}: {String.slice raw 0 (if String.len raw > 300 then 300 else String.len raw)}"
      else (case J.parse raw |>? J.path ["choices"] |>? J.at 0 |>? J.path ["message", "content"] |>? J.text of
          Ok answer -> Ok (raw, answer)
        | Err why -> Err "an answer with no choices[0].message.content: {why}").
run out = dir = "{H.root Unit}/tests/readers";
  key = envOr "DEEPSEEK_API_KEY" "";
  _ = if key == "" then error "readers: set DEEPSEEK_API_KEY in the environment (it is read, never printed or written)" else Unit;
  _ = if H.isFile "{out}/manifest.txt" then Unit else error "readers: run `prepare {out}` first";
  todo = List.filter (fn k -> not (H.isFile "{out}/answers/{keyName k}.txt")) (keys dir);
  _ = print "readers: {List.len todo} requests to {endpoint Unit} as {model Unit}, at most {maxTokens} tokens of answer each";
  failed = List.concat (List.map (fn k -> name = keyName k;
      case request key (readPath "{out}/prompts/{name}.txt") of
        Ok (raw, answer) -> _ = write "{out}/raw/{name}.json" raw; _ = write "{out}/answers/{name}.txt" answer; []
      | Err why -> _ = print "no answer for {name}: {why}"; [name]) todo);
  print "readers: {List.len todo - List.len failed} answers stored, {List.len failed} missing; run again to ask for the missing ones".

sum f ms = List.fold (fn acc m -> acc + f m) 0 ms.
line label ms = n = List.len ms;
  "{label}\t{n}\t{sum (fn m -> (a, _, _, _, _, _) = m; a) ms}\t{sum (fn m -> (_, b, _, _, _, _) = m; b) ms}\t{sum (fn m -> (_, _, c, _, _, _) = m; c) ms}\t{sum (fn m -> (_, _, _, d, _, _) = m; d) ms}\t{sum (fn m -> (_, _, _, d, e, _) = m; d * e) ms}\t{sum (fn m -> (_, _, _, _, _, f) = m; f) ms}".
uniq xs = List.fold (fn acc x -> if List.has x acc then acc else List.append acc [x]) [] xs.
solved m = (_, _, _, d, e, _) = m; d * e.
score out = root = H.root Unit; dir = "{root}/tests/readers"; work = tempDir "fpr-readers";
  have = List.filter (fn k -> H.isFile "{out}/answers/{keyName k}.txt") (keys dir);
  missing = List.len (keys dir) - List.len have;
  marked = List.map (fn k -> (c, v, x) = k; name = nameOf c;
      (k, mark root work c (readPath "{dir}/cases/{name}.fpr") (readPath "{dir}/cases/{name}.fixed.fpr") (readPath "{out}/answers/{keyName k}.txt"))) have;
  _ = write "{out}/results.tsv" (String.join "\n" (List.append ["# case\tfamily\tsplit\tvariant\tcontext\tparsed\tline\tcause\taccepted\tsmall\texact"]
      (List.map (fn r -> (k, m) = r; (c, v, x) = k; (name, family, split, _, _, _) = c; (a, b, cc, d, e, f) = m; "{name}\t{family}\t{split}\t{v}\t{x}\t{a}\t{b}\t{cc}\t{d}\t{e}\t{f}") marked)) + "\n");
  families = uniq (List.map (fn c -> (_, family, _, _, _, _) = c; family) (cases dir));
  pick family v x = List.concat (List.map (fn r -> (k, m) = r; (c, kv, kx) = k; (_, f, _, _, _, _) = c; if (family == "all" or f == family) and kv == v and kx == x then [m] else []) marked);
  _ = print "group\tanswers\tparsed\tline\tcause\taccepted\trepaired\texact";
  _ = List.map (fn family -> List.map (fn x -> List.map (fn v -> print (line "{family} {x} {if v == "S" then "source only" else "with message"}" (pick family v x))) variants) contexts) (List.append families ["all"]);
  # the same case and context, with and without the message
  pairs = List.concat (List.map (fn r -> (k, m) = r; (c, v, x) = k;
      if v != "D" then [] else (case List.filter (fn o -> (ok, _) = o; (oc, ov, ox) = ok; nameOf oc == nameOf c and ov == "S" and ox == x) marked of
          (_, sm) :: _ -> [(solved m, solved sm)] | [] -> [])) marked);
  gained = List.len (List.filter (fn p -> (d, s) = p; d == 1 and s == 0) pairs);
  lost = List.len (List.filter (fn p -> (d, s) = p; d == 0 and s == 1) pairs);
  _ = print "pairs (same case and context): {List.len pairs}; repaired only with the message {gained}; only without it {lost}";
  print "readers: {List.len have} answers marked, {missing} missing; rows in {out}/results.tsv. `cause` is a word filter: read the sentences before using it.".

go argv = case argv of
    ["selftest"] -> selftest Unit
  | ["prepare", out] -> prepare out
  | ["run", out] -> run out
  | ["score", out] -> score out
  | _ -> error "usage: sol tests/readers/readers.sol selftest | prepare OUT | run OUT | score OUT".
>! go (args Unit).
