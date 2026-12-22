# Small CLI; Markdown by default, --source for an isolated raw block.
#
#   fpr sol tools/neomath/neomath.sol check FILE [--source] [--draft-not]
#   fpr sol tools/neomath/neomath.sol render FILE [--slash] [--vector-style arrow|bold|overline]
#
# Exit status: 0 for sound syntax, 1 for syntax errors, 2 for file or option errors.
Y = use "syntax".
X = use "latex".
S = use "std/string".
CLI = use "../../sol/lib/cli".

usage : String .
usage = "usage: neomath.sol check|render FILE [--source] [--draft-not] [--slash] [--vector-style arrow|bold|overline] [--format latex]".

options = [
  CLI.Option "source" "" CLI.Switch,         # treat the input as raw NeoMath
  CLI.Option "draft-not" "" CLI.Switch,      # compare against literal §10 unary not
  CLI.Option "slash" "" CLI.Switch,          # slash rather than fraction typography
  CLI.Option "vector-style" "" CLI.One,      # override the document's vectors; matrices are always boldface
  CLI.Option "format" "" CLI.One].

# (exit status, stdout, stderr)
Answer = Type (Answer Int String String).
refused why = Answer 2 "" "{why}\n".

# `<!-- neomath: vectors=bold -->` as the first nonblank line
documentVectors : String -> String .
documentVectors contents =
  first = case List.filter (fn line -> line != "") (List.map S.trim (S.lines contents)) of line :: _ -> line | [] -> "";
  if not (S.startsWith "<!--" first and S.endsWith "-->" first) then "" else
    setting = S.trim (S.slice 4 (String.len first - 3) first);
    if not (S.startsWith "neomath:" setting) then "" else
      choice = S.trimLeft (S.dropLeft 8 setting);
      word = S.dropLeft 8 choice;
      if S.startsWith "vectors=" choice and S.allChars (fn c -> c >= 97 and c <= 122) word then word else "".

process parsed command path contents =
  raw = CLI.flag "source" parsed;
  profile = if CLI.flag "draft-not" parsed then Y.DraftNot else Y.Standard;
  (fences, unclosed) = if raw then ([Y.Fence 1 (Y.sourceLines contents)], []) else Y.extractFences contents;
  results = List.map (fn fence -> case fence of Y.Fence line lines -> (line, Y.parseLines profile lines)) fences;
  # an unclosed fence is the last thing in a document, so this is source order
  errors = List.append (List.concat (List.map (fn result -> case result of (_, Err why) -> [why] | _ -> []) results)) unclosed;
  if errors != [] then Answer 1 "" (String.join "" (List.map (fn why -> Y.formatDiagnostic path why + "\n") errors))
  else if command == "check" then Answer 0 "{path}: {List.len results} block(s) checked; no syntax errors.\n" ""
  else
    chosen = CLI.valueOr (if raw then "" else documentVectors contents) "vector-style" parsed;
    case X.vectorsNamed (if chosen == "" then "arrow" else chosen) of
        Err why -> refused "{path}: {why}"
      | Ok vectors ->
          style = X.Style (not (CLI.flag "slash" parsed)) vectors;
          title = List.last (String.split 47 path);
          display = fn result -> case result of
              (line, Ok (nodes, _)) -> "% {title}:{line}\n\\[\n{X.block style nodes}\n\\]\n"
            | _ -> "";
          Answer 0 (String.join "" (List.map display results)) "".

# A plain read: a transactional one locks beside the file, which a read-only folder refuses.
readText path = case Stream.openRead path 65536 of
    Err why -> Err "{why}"
  | Ok reader ->
      (result, rest) = Stream.foldChunks (fn acc chunk -> chunk :: acc) [] reader;
      _ = unwrap (Stream.closeRead rest);
      (case result of
          Err why -> Err "{why}"
        | Ok chunks -> (case Utf8.decode (Bytes.concat (List.rev chunks)) of
              Ok text -> Ok text
            | Err _ -> Err "{path}: not a UTF-8 text file")).

answer argv = case CLI.parse options argv of
    Err why -> refused "{why}\n{usage}"
  | Ok parsed -> (case CLI.operands parsed of
      [command, path] ->
        if not (List.has command ["check","render"]) then refused "neomath: unknown command '{command}'\n{usage}"
        else if CLI.valueOr "latex" "format" parsed != "latex" then refused "neomath: the only format is latex\n{usage}"
        else (case readText path of
            Err why -> refused why
          | Ok contents -> process parsed command path contents)
    | _ -> refused usage).

>! Answer status out err = answer (args Unit);
   _ = unwrap (IO.stdoutText out);
   _ = unwrap (IO.stderrText err);
   Script.exit status.
