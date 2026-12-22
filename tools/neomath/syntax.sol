# Standalone NeoMath v0.1 reference syntax; no name resolution or evaluation.
#
#   parseSource defaults text     : Result (List Node) Diagnostic
#   parseLines profile lines      : Result (List Node, List Token) Diagnostic
#   extractFences markdown        : (List Fence, List Diagnostic)
#
# Text is UTF-8 bytes here, and columns count characters (`column`).
S = use "std/string".
L = use "std/list".

# line, column, end line, end column: one-based, with an exclusive end
Span = Type (Span Int Int Int Int).
# kind, text, span: a word or an operator is its own kind
Token = Type (Token String String Span).
# code, span, message, repair ("" for none)
Diagnostic = Type (Diagnostic String Span String String).
# text, line number, Markdown fence indentation stripped from this line
SourceLine = Type (SourceLine String Int Int).
# opening line, content
Fence = Type (Fence Int (List SourceLine)).
# `Text` holds what is not a node: a name, a number, an operator, a literal index
Node = Type (Text String | Node String (List Node) Span).

# How `not` binds: over a whole relation, or as §10 of the first draft had it, to one operand.
Profile = Type (Standard | DraftNot).

spanOf : Token -> Span .
spanOf token = case token of Token _ _ span -> span.
through : Span -> Span -> Span .
through a b = case a of Span line col _ _ -> (case b of Span _ _ endLine endCol -> Span line col endLine endCol).

formatDiagnostic : String -> Diagnostic -> String .
formatDiagnostic filename diagnostic = case diagnostic of
  Diagnostic code (Span line col _ _) message repair ->
    suffix = if repair == "" then "" else " Help: {repair}";
    "{filename}:{line}:{col}: error {code}: {message}{suffix}".

# a token in a message; a prime reads better in double quotes
quote : String -> String .
quote text = if text == "'" then "\"'\"" else "'{text}'".

# A stable structural fixture without source positions, in the JSON of fixtures/*.json.
shape : (node : Node | measure node) -> String .
shape node = case node of
    Text text -> quoted text
  | Node kind args _ -> "[{String.join "," (quoted kind :: shapes args)}]".
shapes : (nodes : List Node | measure nodes) -> List String .
shapes nodes = case nodes of [] -> [] | node :: rest -> shape node :: shapes rest.
quoted : String -> String .
quoted text = "\"{text}\"".

# ---- Markdown fences ---------------------------------------------------------
# CommonMark-style top-level fences: up to 3 spaces; matching character and
# closing length >= opening length. Track *all* fences, not just NeoMath.

# how many times code `c` repeats from byte `i`
runLength : Int -> String -> Int -> Int .
runLength c text i = runGo c text i (String.len text - i).
runGo : Int -> String -> Int -> (rem : Int | measure rem) -> Int .
runGo c text i rem = if rem <= 0 then 0
  else if String.at text i == c then 1 + runGo c text (i + 1) (rem - 1) else 0.
from : Int -> String -> String .
from i text = S.dropLeft i text.

# opening line, indentation, marker code, marker length, is it NeoMath, content so far (reversed)
Open = Type (Open Int Int Int Int Bool (List SourceLine)).
State = Type (Outside | Inside Open).

openFence : Int -> String -> State .
openFence number line =
  indent = runLength 32 line 0;
  marker = if indent < String.len line then String.at line indent else 0;
  length = if marker == 96 or marker == 126 then runLength marker line indent else 0;
  info = from (indent + length) line;
  if indent > 3 or length < 3 or (marker == 96 and S.contains "`" info) then Outside
  else
    selected = case S.words info of word :: _ -> word == "neomath" | [] -> False;
    Inside (Open number indent marker length selected []).

closes : Int -> Int -> String -> Bool .
closes marker length line =
  indent = runLength 32 line 0;
  count = runLength marker line indent;
  indent <= 3 and count >= length and S.allChars (fn c -> c == 32 or c == 9) (from (indent + count) line).

# the lines of a text with their one-based numbers
numbered : String -> List (Int, String) .
numbered text = lines = S.lines text; List.zip (L.range 1 (List.len lines)) lines.

extractFences : String -> (List Fence, List Diagnostic) .
extractFences markdown =
  (state, found) = L.fold fenceLine (Outside, []) (numbered markdown);
  errors = case state of
      Inside (Open start indent _ length True _) ->
        [Diagnostic "NM001" (Span start (indent + 1) start (indent + length + 1))
          "I found an unclosed NeoMath fence." "Close it with the matching fence marker."]
    | _ -> [];
  (List.rev found, errors).

fenceLine : (State, List Fence) -> (Int, String) -> (State, List Fence) .
fenceLine acc item =
  (state, found) = acc;
  (number, line) = item;
  case state of
      Outside -> (openFence number line, found)
    | Inside (Open start indent marker length selected content) ->
        if closes marker length line then
          (Outside, if selected then Fence start (List.rev content) :: found else found)
        else if selected then
          spaces = runLength 32 line 0;
          stripped = if spaces < indent then spaces else indent;
          (Inside (Open start indent marker length True (SourceLine (from stripped line) number stripped :: content)), found)
        else (state, found).

# ---- Lexer -------------------------------------------------------------------

reserved : List String .
reserved = ["assume","use","let","prove","given","diff","wrt","where","and","or","not","in","forall","exists","unit","vec","mat"].
# longest first
operators : List String .
operators = ["..","->","!=","<=",">=","=","<",">","+","-","*","/","^",".","_","'","(",")","[","]","\{","\}",",",":",";"].
# a line ending in one of these continues on the next
continues : String -> Bool .
continues kind = List.has kind ["..","->","!=","<=",">=","=","<",">","+","-","*","/","^","and","or","in"].
closerOf : String -> String .
# (compared, because fpr 0.23 and older never match an escape such as "\{" in a pattern)
closerOf open = if open == "\{" then "\}" else case open of "(" -> ")" | "[" -> "]" | _ -> "".

# One-based character column of byte `i`: UTF-8 continuation bytes start no character.
column : String -> Int -> Int .
column text i = 1 + L.fold (fn n c -> if c >= 128 and c < 192 then n else n + 1) 0 (S.codes (S.left i text)).
spanIn : SourceLine -> Int -> Int -> Span .
spanIn src start end = case src of
  SourceLine text number offset -> Span number (offset + column text start) number (offset + column text end).

blanks : String -> Int -> (rem : Int | measure rem) -> Int .
blanks text i rem = if rem <= 0 then 0
  else (c = String.at text i; if c == 32 or c == 9 then 1 + blanks text (i + 1) (rem - 1) else 0).

digitsFrom : String -> Int -> Int .
digitsFrom text i = digitsGo text i (String.len text - i).
digitsGo : String -> Int -> (rem : Int | measure rem) -> Int .
digitsGo text i rem = if rem <= 0 then i
  else if S.isDigit (String.at text i) then digitsGo text (i + 1) (rem - 1) else i.
codeAt : String -> Int -> Int .
codeAt text i = if i < String.len text then String.at text i else 0.

# The end of [0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)? at `i`; `i` itself when there is none.
numberEnd : String -> Int -> Int .
numberEnd text i =
  whole = digitsFrom text i;
  if whole == i then i else
    fraction = if codeAt text whole == 46 then digitsFrom text (whole + 1) else whole;
    mantissa = if fraction > whole + 1 then fraction else whole;
    mark = codeAt text mantissa;
    if mark != 101 and mark != 69 then mantissa else
      sign = codeAt text (mantissa + 1);
      start = if sign == 43 or sign == 45 then mantissa + 2 else mantissa + 1;
      exponent = digitsFrom text start;
      if exponent > start then exponent else mantissa.

# The end of [A-Za-z]([A-Za-z0-9]|_[A-Za-z])* at `i`; `i` itself when there is none.
nameEnd : String -> Int -> Int .
nameEnd text i = if S.isAlpha (codeAt text i) then nameGo text (i + 1) (String.len text - i) else i.
nameGo : String -> Int -> (rem : Int | measure rem) -> Int .
nameGo text i rem =
  c = codeAt text i;
  if rem <= 0 then i
  else if S.isAlpha c or S.isDigit c then nameGo text (i + 1) (rem - 1)
  else if c == 95 and S.isAlpha (codeAt text (i + 1)) then nameGo text (i + 1) (rem - 1)
  else i.

# the whole character at byte `i`
characterAt : String -> Int -> String .
characterAt text i =
  rest = L.takeWhile (fn c -> c >= 128 and c < 192) (S.codes (from (i + 1) text));
  S.slice i (i + 1 + List.len rest) text.

# the token at byte `i`, which is neither blank nor a comment
tokenAt : SourceLine -> String -> Int -> Result (Token, Int) Diagnostic .
tokenAt src text i =
  made kind end = Ok (Token kind (S.slice i end text) (spanIn src i end), end);
  number = numberEnd text i;
  name = nameEnd text i;
  if number > i then made "NUMBER" number
  else if name > i then
    word = S.slice i name text;
    made (if List.has word reserved then word else "NAME") name
  else (case List.filter (fn op -> S.slice i (i + String.len op) text == op) operators of
      op :: _ -> made op (i + String.len op)
    | [] ->
        bad = characterAt text i;
        Err (Diagnostic "NM001" (spanIn src i (i + String.len bad)) "I do not recognize {quote bad}." "")).

# Reversed tokens and comments, open indentation levels and delimiters (innermost
# first), whether the last line continues, and the position to report at the end.
Lexer = Type (Lexer (List Token) (List Token) (List Int) (List Token) Bool Span).

lexLines : List SourceLine -> Result (List Token, List Token) Diagnostic .
lexLines lines = lexGo (Lexer [] [] [0] [] False (Span 1 1 1 1)) lines.
lexGo : Lexer -> (lines : List SourceLine | measure lines) -> Result (List Token, List Token) Diagnostic .
lexGo state lines = case lines of
    src :: rest -> (case lexLine state src of Ok next -> lexGo next rest | Err why -> Err why)
  | [] -> (case state of Lexer tokens comments indents delimiters _ end -> (case delimiters of
        Token kind _ span :: _ ->
          Err (Diagnostic "NM001" span "I found an unclosed '{kind}'." "Add a matching '{closerOf kind}'.")
      | [] ->
          dedents = List.map (fn _ -> Token "DEDENT" "" end) (List.drop 1 indents);
          Ok (List.rev (Token "EOF" "" end :: List.append dedents tokens), List.rev comments))).

lexLine : Lexer -> SourceLine -> Result Lexer Diagnostic .
lexLine state src = case state of
  Lexer tokens comments indents delimiters continued _ -> (case src of
    SourceLine text _ _ ->
      end = spanIn src (String.len text) (String.len text);
      leading = blanks text 0 (String.len text);
      tab = String.find 9 text;
      inside = delimiters != [];
      if not inside and tab >= 0 and tab < leading then
        Err (Diagnostic "NM002" (spanIn src tab (tab + 1)) "I found a tab in leading indentation." "Use spaces for indentation.")
      else if leading == String.len text then Ok (Lexer tokens comments indents delimiters continued end)
      else if String.at text leading == 35 then
        Ok (Lexer tokens (commentAt src text leading :: comments) indents delimiters continued end)
      else
        opened = if inside or continued then Ok (tokens, indents) else layout src leading tokens indents;
        opened |>? (fn pair -> (laid, levels) = pair;
          scan src text leading (String.len text - leading) (Lexer laid comments levels delimiters False end))).

commentAt : SourceLine -> String -> Int -> Token .
commentAt src text i = Token "COMMENT" (from i text) (spanIn src i (String.len text)).

# INDENT or DEDENT tokens for a statement that starts at column `leading`
layout : SourceLine -> Int -> List Token -> List Int -> Result (List Token, List Int) Diagnostic .
layout src leading tokens indents =
  level = case indents of top :: _ -> top | [] -> 0;
  if leading > level then Ok (Token "INDENT" "" (spanIn src 0 leading) :: tokens, leading :: indents)
  else if not (List.has leading indents) then
    Err (Diagnostic "NM002" (spanIn src 0 (if leading > 1 then leading else 1))
      "This dedent does not match an open indentation level." "Align the statement with an enclosing block.")
  else
    closed = L.takeWhile (fn open -> open > leading) indents;
    dedents = List.map (fn _ -> Token "DEDENT" "" (spanIn src leading leading)) closed;
    Ok (List.append dedents tokens, List.drop (List.len closed) indents).

# the tokens of one line from byte `i`; `rem` bounds what is left of it
scan : SourceLine -> String -> Int -> (rem : Int | measure rem) -> Lexer -> Result Lexer Diagnostic .
scan src text i rem state = case state of
  Lexer tokens comments indents delimiters _ end ->
    if rem <= 0 then Ok (endLine state)
    else if i >= String.len text then Ok (endLine state)
    else
      c = String.at text i;
      if c == 32 or c == 9 then scan src text (i + 1) (rem - 1) state
      else if c == 35 then Ok (endLine (Lexer tokens (commentAt src text i :: comments) indents delimiters False end))
      else if c == 61 and codeAt text (i + 1) == 62 then
        Err (Diagnostic "NM001" (spanIn src i (i + 2)) "NeoMath has no anonymous functions." "Define a named function on a separate line.")
      else (case tokenAt src text i of
          Err why -> Err why
        | Ok (token, next) -> (case delimit token delimiters of
              Err why -> Err why
            | Ok open -> scan src text next (rem - 1) (Lexer (token :: tokens) comments indents open False end))).

# A line ends its statement unless a delimiter is open or its last token continues.
# `scan` is reached only for a line with a token on it, so the first token is this line's.
endLine : Lexer -> Lexer .
endLine state = case state of
  Lexer tokens comments indents delimiters _ end ->
    continued = case tokens of Token kind _ _ :: _ -> continues kind | [] -> False;
    if delimiters == [] and not continued
      then Lexer (Token "NEWLINE" "" end :: tokens) comments indents delimiters False end
      else Lexer tokens comments indents delimiters continued end.

# the open delimiters after `token`
delimit : Token -> List Token -> Result (List Token) Diagnostic .
delimit token open = case token of
  Token kind _ span ->
    if closerOf kind != "" then Ok (token :: open)
    else if not (List.has kind [")","]","\}"]) then Ok open
    else
      unexpected repair = Err (Diagnostic "NM001" span "Unexpected closing delimiter '{kind}'." repair);
      case open of
          [] -> unexpected "Remove this delimiter."
        | Token last _ _ :: rest ->
            if closerOf last == kind then Ok rest else unexpected "Use '{closerOf last}' instead.".

# ---- Parser ------------------------------------------------------------------
# Recursive descent. A cursor holds the profile, the tokens left and the last
# token taken, whose end closes every node's span. The list never runs out: it
# ends with EOF, which `take` leaves in place.
#
# `fuel` proves that the parser stops. Between two tokens it makes at most
# `perToken` nested calls, so `fuelFor` covers any input and a run cannot end
# for lack of it.

Cursor = Type (Cursor Profile (List Token) Token).
start : Profile -> List Token -> Cursor .
start profile tokens = Cursor profile tokens (Token "START" "" (Span 1 1 1 1)).

perToken : Int .
perToken = 32.
fuelFor : List Token -> Int .
fuelFor tokens = perToken * (List.len tokens + 2).
exhausted : Cursor -> Result a Diagnostic .
exhausted cur = failAt cur "This input exceeds the reference parser's recursion limit." "".

current : Cursor -> Token .
current cur = case cur of Cursor _ tokens last -> (case tokens of token :: _ -> token | [] -> last).
kindOf : Cursor -> String .
kindOf cur = case current cur of Token kind _ _ -> kind.
at : List String -> Cursor -> Bool .
at kinds cur = List.has (kindOf cur) kinds.
is : String -> Cursor -> Bool .
is kind cur = kindOf cur == kind.
take : Cursor -> Cursor .
take cur = case cur of
  Cursor profile tokens last -> (case tokens of
      [only] -> Cursor profile tokens only
    | token :: rest -> Cursor profile rest token
    | [] -> cur).
lastSpan : Cursor -> Span .
lastSpan cur = case cur of Cursor _ _ last -> spanOf last.
draftNot : Cursor -> Bool .
draftNot cur = case cur of Cursor profile _ _ -> profile == DraftNot.

failAt : Cursor -> String -> String -> Result a Diagnostic .
failAt cur message repair = Err (Diagnostic "NM001" (spanOf (current cur)) message repair).
failLayout : Cursor -> String -> String -> Result a Diagnostic .
failLayout cur message repair = Err (Diagnostic "NM002" (spanOf (current cur)) message repair).
badPeriod : Cursor -> Result a Diagnostic .
badPeriod cur = failAt cur "A period is not a statement terminator; dots belong inside numbers or qualified names."
  "Remove the period, or complete the number or qualified name.".
found : Cursor -> String .
found cur = case current cur of Token kind text _ -> if text == "" then kind else text.

expect : String -> Cursor -> Result Cursor Diagnostic .
expect kind cur =
  if is kind cur then Ok (take cur)
  else if is "." cur then badPeriod cur
  else failAt cur "I expected {quote kind}, but found {quote (found cur)}." "".

# a node from `from` to the last token taken
node : String -> Span -> List Node -> Cursor -> Node .
node kind first args cur = Node kind args (through first (lastSpan cur)).
nodeSpan : Node -> Span .
nodeSpan tree = case tree of Node _ _ span -> span | Text _ -> Span 1 1 1 1.
nodeKind : Node -> String .
nodeKind tree = case tree of Node kind _ _ -> kind | Text _ -> "".
nodeArgs : Node -> List Node .
nodeArgs tree = case tree of Node _ args _ -> args | Text _ -> [].

# statements up to `stop`, which stays
block : (fuel : Int | measure fuel) -> String -> List Node -> Cursor -> Result (List Node, Cursor) Diagnostic .
block fuel stop done cur =
  if fuel <= 0 then exhausted cur
  else if is stop cur then Ok (List.rev done, cur)
  else if at ["NEWLINE",";"] cur then block (fuel - 1) stop done (take cur)
  else if is "INDENT" cur then noBlock cur
  else if at ["DEDENT","EOF"] cur then failAt cur "Unexpected end of block." ""
  else statement (fuel - 1) cur |>? (fn got -> (parsed, after) = got;
    if is "." after then badPeriod after
    else if not (at ["NEWLINE",";",stop] after) then notEnded after
    else if not (is "NEWLINE" after) then
      block (fuel - 1) stop (parsed :: done) (if is ";" after then take after else after)
    else
      next = take after;
      if not (is "INDENT" next) then block (fuel - 1) stop (parsed :: done) next
      else if not (List.has (nodeKind parsed) ["assume","given","diff"]) then noBlock next
      else block (fuel - 1) "DEDENT" [] (take next) |>? (fn inner -> (children, closing) = inner;
        closed = take closing;
        scoped = node (nodeKind parsed) (nodeSpan parsed) (List.append (nodeArgs parsed) children) closed;
        block (fuel - 1) stop (scoped :: done) closed)).

noBlock : Cursor -> Result a Diagnostic .
noBlock cur = failLayout cur "Unexpected indent. Only assume, given and diff wrt can open a block." "Dedent this statement.".
notEnded : Cursor -> Result a Diagnostic .
notEnded cur =
  if at ["NAME","NUMBER","vec","mat","[","\{"] cur then
    failAt cur "I expected an operator or statement ending, not an adjacent expression."
      "Insert an explicit operator such as '*', or start a new statement."
  else failAt cur "I expected a newline or statement ending." "".

# wrap a parsed node as the only argument of another
wrap : String -> Span -> (Node, Cursor) -> (Node, Cursor) .
wrap kind first got = (inner, cur) = got; (node kind first [inner] cur, cur).

statement : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
statement fuel cur =
  first = spanOf (current cur);
  if fuel <= 0 then exhausted cur
  else case kindOf cur of
      "assume" -> expr (fuel - 1) (take cur) |> mapOk (wrap "assume" first)
    | "prove" -> expr (fuel - 1) (take cur) |> mapOk (wrap "prove" first)
    | "given" -> declarationOrExpr (fuel - 1) (take cur) |> mapOk (wrap "given" first)
    | "diff" -> expect "wrt" (take cur) |>? name |> mapOk (wrap "diff" first)
    | "use" -> qualified (take cur) |>? (fn got -> (library, after) = got;
          if is "(" after then call (fuel - 1) library after else Ok got) |> mapOk (wrap "use" first)
    | "let" -> target (take cur) |>? (fn got -> (named, after) = got;
          if is "(" after then parameters named after else Ok got) |>? (fn got -> (left, after) = got;
          expect "=" after |>? (fn body -> expr (fuel - 1) body)
            |> mapOk (fn right -> (value, end) = right; (node "let" first [left, value] end, end)))
    | _ -> declarationOrExpr (fuel - 1) cur.

# the (x, y) of `let f(x, y) = ...`: names only
parameters : Node -> Cursor -> Result (Node, Cursor) Diagnostic .
parameters named cur =
  opened = take cur;
  listed = if is ")" opened then Ok ([], opened) else names (tokensLeft opened) [] opened;
  listed |>? (fn got -> (params, after) = got;
    expect ")" after |> mapOk (fn end -> (node "call" (nodeSpan named) (named :: params) end, end))).
tokensLeft : Cursor -> Int .
tokensLeft cur = case cur of Cursor _ tokens _ -> List.len tokens.
names : (left : Int | measure left) -> List Node -> Cursor -> Result (List Node, Cursor) Diagnostic .
names left done cur = if left <= 0 then exhausted cur
  else (case name cur of
      Err why -> Err why
    | Ok (one, after) ->
        if is "," after then names (left - 1) (one :: done) (take after)
        else Ok (List.rev (one :: done), after)).

# `targets : type`, or else an expression from the same place
declarationOrExpr : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
declarationOrExpr fuel cur =
  if fuel <= 0 then exhausted cur
  else case targets (tokensLeft cur) [] cur of
      Ok (declared, after) ->
        if not (is ":" after) then expr (fuel - 1) cur
        else expr (fuel - 1) (take after) |> mapOk (fn got -> (kind, end) = got;
          first = case declared of one :: _ -> nodeSpan one | [] -> nodeSpan kind;
          (node "declaration" first (List.append declared [kind]) end, end))
    | Err _ -> expr (fuel - 1) cur.
targets : (left : Int | measure left) -> List Node -> Cursor -> Result (List Node, Cursor) Diagnostic .
targets left done cur = if left <= 0 then exhausted cur
  else (case target cur of
      Err why -> Err why
    | Ok (one, after) ->
        if is "," after then targets (left - 1) (one :: done) (take after)
        else Ok (List.rev (one :: done), after)).

expr : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
expr fuel cur =
  if fuel <= 0 then exhausted cur
  else if not (at ["forall","exists"] cur) then arrow (fuel - 1) cur
  else
    first = spanOf (current cur);
    name (take cur) |>? (fn bound -> (variable, afterName) = bound;
      expect "in" afterName |>? (fn inside -> range (fuel - 1) inside) |>? (fn over -> (domain, afterDomain) = over;
        expect ":" afterDomain |>? (fn body -> expr (fuel - 1) body)
          |> mapOk (fn got -> (holds, end) = got;
            (node "quantifier" first [Text (kindOf cur), variable, domain, holds] end, end)))).

binary : String -> Node -> (Node, Cursor) -> (Node, Cursor) .
binary op left got = (right, cur) = got; (node "binary" (nodeSpan left) [Text op, left, right] cur, cur).

arrow : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
arrow fuel cur = if fuel <= 0 then exhausted cur
  else infix (fuel - 1) Disjunction cur |>? (fn got -> (left, after) = got;
    if is "->" after then arrow (fuel - 1) (take after) |> mapOk (binary "->" left) else Ok got).

# The left-associative operators, loosest first.
Level = Type (Disjunction | Conjunction | Additive | Product | UnitProduct).
levelOps : Level -> List String .
levelOps level = case level of
    Disjunction -> ["or"]
  | Conjunction -> ["and"]
  | Additive -> ["+","-"]
  | Product -> ["*","/"]
  | UnitProduct -> ["*","/"].
operand : (fuel : Int | measure fuel) -> Level -> Cursor -> Result (Node, Cursor) Diagnostic .
operand fuel level cur = if fuel <= 0 then exhausted cur
  else case level of
      Disjunction -> infix (fuel - 1) Conjunction cur
    | Conjunction -> negation (fuel - 1) cur
    | Additive -> infix (fuel - 1) Product cur
    | Product -> unary (fuel - 1) cur
    | UnitProduct -> unitFactor (fuel - 1) cur.
infix : (fuel : Int | measure fuel) -> Level -> Cursor -> Result (Node, Cursor) Diagnostic .
infix fuel level cur = if fuel <= 0 then exhausted cur
  else operand (fuel - 1) level cur |>? (fn left -> infixRest (fuel - 1) level left).
infixRest : (fuel : Int | measure fuel) -> Level -> (Node, Cursor) -> Result (Node, Cursor) Diagnostic .
infixRest fuel level got =
  (left, cur) = got;
  if fuel <= 0 then exhausted cur
  else if not (at (levelOps level) cur) then Ok got
  else operand (fuel - 1) level (take cur) |>? (fn right ->
    infixRest (fuel - 1) level (binary (kindOf cur) left right)).

negation : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
negation fuel cur = if fuel <= 0 then exhausted cur
  else if is "not" cur and not (draftNot cur) then negation (fuel - 1) (take cur) |> mapOk (prefix cur)
  else range (fuel - 1) cur |>? (fn got -> (left, after) = got; relation (fuel - 1) (nodeSpan left) [left] after).
# the unary operator at `cur`, applied
prefix : Cursor -> (Node, Cursor) -> (Node, Cursor) .
prefix cur got = (value, end) = got; (node "unary" (spanOf (current cur)) [Text (kindOf cur), value] end, end).

# a chain `a < b <= c`, kept as one node; `parts` is reversed
relation : (fuel : Int | measure fuel) -> Span -> List Node -> Cursor -> Result (Node, Cursor) Diagnostic .
relation fuel first parts cur =
  if fuel <= 0 then exhausted cur
  else if at ["=","!=","<","<=",">",">=","in"] cur then
    range (fuel - 1) (take cur) |>? (fn got -> (right, after) = got;
      relation (fuel - 1) first (right :: Text (kindOf cur) :: parts) after)
  else case parts of
      [only] -> Ok (only, cur)
    | _ -> Ok (node "relation" first (List.rev parts) cur, cur).

range : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
range fuel cur = if fuel <= 0 then exhausted cur
  else infix (fuel - 1) Additive cur |>? (fn got -> (left, after) = got;
    if is ".." after then infix (fuel - 1) Additive (take after) |> mapOk (binary ".." left) else Ok got).

unary : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
unary fuel cur = if fuel <= 0 then exhausted cur
  else if at ["+","-"] cur or (is "not" cur and draftNot cur) then unary (fuel - 1) (take cur) |> mapOk (prefix cur)
  else postfix (fuel - 1) cur |>? (fn got -> (left, after) = got;
    if is "^" after then unary (fuel - 1) (take after) |> mapOk (binary "^" left) else Ok got).

name : Cursor -> Result (Node, Cursor) Diagnostic .
name cur = expect "NAME" cur |> mapOk (fn after ->
  (case current cur of Token _ text span -> node "name" span [Text text] after, after)).

adjacent : Span -> Span -> Bool .
adjacent a b = case a of Span _ _ endLine endCol -> (case b of Span line col _ _ -> endLine == line and endCol == col).

# x, or a dotted name with no spaces inside
qualified : Cursor -> Result (Node, Cursor) Diagnostic .
qualified cur = name cur |>? (fn got -> (first, after) = got;
  dotted (tokensLeft after) after |> mapOk (fn more -> (parts, end) = more;
    if parts == [] then got else (node "qualified" (nodeSpan first) (List.append (nodeArgs first) parts) end, end))).
dotted : (left : Int | measure left) -> Cursor -> Result (List Node, Cursor) Diagnostic .
dotted left cur = if left <= 0 then Ok ([], cur)
  else if not (is "." cur) then Ok ([], cur)
  else
    dot = spanOf (current cur);
    afterDot = take cur;
    case current afterDot of Token kind text span ->
      if kind != "NAME" or not (adjacent (lastSpan cur) dot) or not (adjacent dot span) then badPeriod cur
      else dotted (left - 1) (take afterDot) |> mapOk (fn got -> (rest, end) = got; (Text text :: rest, end)).

literalIndex : (Node, Cursor) -> Result (Node, Cursor) Diagnostic .
literalIndex got =
  (base, cur) = got;
  after = take cur;
  mark = spanOf (current cur);
  case current after of Token kind text span ->
    if kind != "NUMBER" or not (S.allChars S.isDigit text) or not (adjacent (nodeSpan base) mark) or not (adjacent mark span)
      then failAt cur "A subscript must be an adjacent nonnegative integer." "Use x_1 or index(x, expression)."
      else (end = take after; Ok (node "index" (nodeSpan base) [base, Text text] end, end)).
indexedName : Cursor -> Result (Node, Cursor) Diagnostic .
indexedName cur = name cur |>? (fn got -> (_, after) = got; if is "_" after then literalIndex got else Ok got).

# what a declaration or `let` can name
target : Cursor -> Result (Node, Cursor) Diagnostic .
target cur = if at ["vec","mat"] cur then marker cur else indexedName cur.
marker : Cursor -> Result (Node, Cursor) Diagnostic .
marker cur = expect "(" (take cur) |>? indexedName |>? (fn got -> (named, after) = got;
  expect ")" after |> mapOk (fn end -> (node (kindOf cur) (spanOf (current cur)) [named] end, end))).

call : (fuel : Int | measure fuel) -> Node -> Cursor -> Result (Node, Cursor) Diagnostic .
call fuel base cur = if fuel <= 0 then exhausted cur
  else items (fuel - 1) ")" (take cur) |> mapOk (fn got -> (args, end) = got;
    (node "call" (nodeSpan base) (base :: args) end, end)).

# expressions separated by commas, through the closing `end`
items : (fuel : Int | measure fuel) -> String -> Cursor -> Result (List Node, Cursor) Diagnostic .
items fuel end cur = if fuel <= 0 then exhausted cur
  else if is end cur then Ok ([], take cur)
  else itemsFrom (fuel - 1) end [] cur.
itemsFrom : (fuel : Int | measure fuel) -> String -> List Node -> Cursor -> Result (List Node, Cursor) Diagnostic .
itemsFrom fuel end done cur = if fuel <= 0 then exhausted cur
  else expr (fuel - 1) cur |>? (fn got -> (one, after) = got;
    if is "," after then itemsFrom (fuel - 1) end (one :: done) (take after)
    else expect end after |> mapOk (fn closed -> (List.rev (one :: done), closed))).

postfix : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
postfix fuel cur = if fuel <= 0 then exhausted cur
  else primary (fuel - 1) cur |>? (fn base -> postfixRest (fuel - 1) base).
# A unit ends the postfix chain: `5 unit(m)'` is not a primed quantity.
postfixRest : (fuel : Int | measure fuel) -> (Node, Cursor) -> Result (Node, Cursor) Diagnostic .
postfixRest fuel got =
  (base, cur) = got;
  if fuel <= 0 then exhausted cur
  else case kindOf cur of
      "(" -> call (fuel - 1) base cur |>? (fn next -> postfixRest (fuel - 1) next)
    | "_" -> literalIndex got |>? (fn next -> postfixRest (fuel - 1) next)
    | "'" -> (end = take cur; postfixRest (fuel - 1) (node "prime" (nodeSpan base) [base] end, end))
    | "unit" -> unit (fuel - 1) cur |> mapOk (fn measured -> (label, end) = measured;
        (node "quantity" (nodeSpan base) [base, label] end, end))
    | _ -> Ok got.

primary : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
primary fuel cur = if fuel <= 0 then exhausted cur
  else case current cur of Token kind text span -> (case kind of
      "NUMBER" -> (end = take cur; Ok (node "number" span [Text text] end, end))
    | "NAME" -> qualified cur
    | "vec" -> marker cur
    | "mat" -> marker cur
    | "unit" -> unit (fuel - 1) cur
    | "(" -> itemsFrom (fuel - 1) ")" [] (take cur) |> mapOk (fn got -> (inner, end) = got;
        (node (if List.len inner == 1 then "group" else "tuple") span inner end, end))
    | "[" -> items (fuel - 1) "]" (take cur) |> mapOk (fn got -> (inner, end) = got; (node "list" span inner end, end))
    | "." -> badPeriod cur
    | _ ->
        if kind == "\{" then items (fuel - 1) "\}" (take cur) |> mapOk (fn got -> (inner, end) = got; (node "set" span inner end, end))
        else failAt cur "I expected an expression, but found {quote (found cur)}." "Supply an expression.").

unit : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
unit fuel cur = if fuel <= 0 then exhausted cur
  else expect "(" (take cur) |>? (fn inside -> infix (fuel - 1) UnitProduct inside) |>? (fn got -> (inner, after) = got;
    expect ")" after |> mapOk (fn end -> (node "unit" (spanOf (current cur)) [inner] end, end))).

unitFactor : (fuel : Int | measure fuel) -> Cursor -> Result (Node, Cursor) Diagnostic .
unitFactor fuel cur = if fuel <= 0 then exhausted cur
  else
    base = case current cur of Token kind text span -> (
      if kind == "NAME" then name cur
      else if kind == "NUMBER" and text == "1" then (end = take cur; Ok (node "number" span [Text "1"] end, end))
      else if kind == "(" then infix (fuel - 1) UnitProduct (take cur) |>? (fn got -> (inner, after) = got;
        expect ")" after |> mapOk (fn end -> (node "group" span [inner] end, end)))
      else failAt cur "I expected a unit name, 1, or a parenthesized unit expression." "");
    base |>? (fn got -> (_, after) = got; if is "^" after then unitPower got else Ok got).
unitPower : (Node, Cursor) -> Result (Node, Cursor) Diagnostic .
unitPower got =
  (factor, cur) = got;
  signed = take cur;
  sign = if at ["+","-"] signed then kindOf signed else "";
  digits = if sign == "" then signed else take signed;
  case current digits of Token kind text span ->
    if kind != "NUMBER" or not (S.allChars S.isDigit text)
      then failAt digits "A unit exponent must be an integer." "Use an integer power such as s^-2."
      else (end = take digits; Ok (binary "^" factor (node "number" span [Text (sign + text)] end, end))).

# ---- Entry points ------------------------------------------------------------

# the statements, and the comments the syntax tree leaves out
parseLines : Profile -> List SourceLine -> Result (List Node, List Token) Diagnostic .
parseLines profile lines = lexLines lines |>? (fn lexed -> (tokens, comments) = lexed;
  block (fuelFor tokens) "EOF" [] (start profile tokens) |> mapOk (fn got -> (nodes, _) = got; (nodes, comments))).

sourceLines : String -> List SourceLine .
sourceLines source = List.map (fn item -> (number, line) = item; SourceLine line number 0) (numbered source).
parseSource : Profile -> String -> Result (List Node) Diagnostic .
parseSource profile source = parseLines profile (sourceLines source) |> mapOk (fn got -> (nodes, _) = got; nodes).
