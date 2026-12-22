# Deterministic LaTeX presentation for the syntax tree (no inferred meaning).
#
#   block (Style fractions vectors) nodes : String     # an aligned environment
#   render style node : String                          # one expression
Y = use "syntax".
S = use "std/string".
L = use "std/list".

Vectors = Type (Arrow | Bold | Overline).
# show division as a fraction, and how vectors look
Style = Type (Style Bool Vectors).

vectorsNamed : String -> Result Vectors String .
vectorsNamed word = case word of
    "arrow" -> Ok Arrow
  | "bold" -> Ok Bold
  | "overline" -> Ok Overline
  | _ -> Err "Unknown NeoMath vector style '{word}'.".

# \command{body}
macro : String -> String -> String .
macro command body = "\\{command}\{{body}\}".
escaped : String -> String .
escaped word = S.replace "_" "\\_" word.
upright : String -> String .
upright word = macro "mathrm" (escaped word).
name : String -> String .
name word = if String.len word == 1 then word else upright word.
italic : String -> String .
italic word = if String.len word == 1 then word else macro "mathit" (escaped word).
bold : String -> String .
bold word = macro "mathbf" (escaped word).
delimited : String -> String -> String -> String .
delimited open close body = "\\left{open}{body}\\right{close}".
parentheses : String -> String .
parentheses body = delimited "(" ")" body.
indexed : String -> String -> String .
indexed base index = "{base}_\{{index}\}".

operator : String -> String .
operator op = case op of
    "*" -> "\\cdot "
  | "!=" -> "\\ne "
  | "<=" -> "\\leq "
  | ">=" -> "\\geq "
  | "in" -> "\\in "
  | "and" -> "\\land "
  | "or" -> "\\lor "
  | "->" -> "\\to "
  | _ -> op.

# 6.67e-011 as a mantissa times a power of ten
literalNumber : String -> String .
literalNumber text =
  mark = S.toLower text |> String.find 101;
  if mark < 0 then text else
    exponent = S.dropLeft (mark + 1) text;
    signed = S.startsWith "-" exponent or S.startsWith "+" exponent;
    stripped = L.dropWhile (fn c -> c == 48) (S.codes (if signed then S.dropLeft 1 exponent else exponent));
    digits = if stripped == [] then "0" else S.fromCodes stripped;
    sign = if S.startsWith "-" exponent and digits != "0" then "-" else "";
    "{S.left mark text}\\cdot 10^\{{sign}{digits}\}".

kindOf : Y.Node -> String .
kindOf tree = Y.nodeKind tree.
textOf : Y.Node -> String .
textOf tree = case tree of Y.Text text -> text | Y.Node _ _ _ -> "".
# the names inside a `name` or `qualified` node, dotted
spelled : Y.Node -> String .
spelled tree = String.join "." (List.map textOf (Y.nodeArgs tree)).

# Only the base identifier carries typography; literal indices stay outside.
# `mark` is "vec", "mat" or "" for a plain name.
marked : Style -> String -> Bool -> (base : Y.Node | measure base) -> String .
marked style mark estimate base = case base of
    Y.Node "index" [inner, Y.Text index] _ -> indexed (marked style mark estimate inner) index
  | _ -> accented style mark estimate (spelled base).
accented : Style -> String -> Bool -> String -> String .
accented style mark estimate word =
  single = String.len word == 1;
  label = case mark of
      "mat" -> bold word
    | "vec" -> (case style of Style _ vectors -> (case vectors of
          Bold -> bold word
        | Overline -> macro "overline" (name word)
        | Arrow -> macro (if single then "vec" else "overrightarrow") (name word)))
    | _ -> name word;
  if estimate then macro (if single then "hat" else "widehat") label else label.

# The named est call is a typesetting convention, not a new AST form.
# "" keeps a compound estimate as an explicit function call.
estimated : Style -> Y.Node -> String .
estimated style value = case value of
    Y.Node "vec" [base] _ -> marked style "vec" True base
  | Y.Node "mat" [base] _ -> marked style "mat" True base
  | Y.Node "name" _ _ -> marked style "" True value
  | Y.Node "index" [Y.Node "name" _ _, _] _ -> marked style "" True value
  | _ -> "".

# D2 is the second derivative, D_{2}
functionName : String -> String .
functionName word =
  order = S.dropLeft 1 word;
  if S.startsWith "D" word and order != "" and S.allChars S.isDigit order then indexed "D" order else italic word.

# the label of a called function that has a name, "" for a computed one such as `f(x)(y)`
callee : (tree : Y.Node | measure tree) -> String .
callee tree = case tree of
    Y.Node "name" _ _ -> functionName (spelled tree)
  | Y.Node "qualified" _ _ -> italic (spelled tree)
  | Y.Node "index" [base, Y.Text index] _ ->
      # Explicit indexing on a name such as D2 must not become D_2_1.
      if List.has (kindOf base) ["name","qualified"] then indexed (italic (spelled base)) index else ""
  | Y.Node "prime" [base] _ -> (case callee base of "" -> "" | label -> "{label}'")
  | _ -> "".

render : Style -> Y.Node -> String .
render style tree = draw style False tree.

drawAll : Style -> Bool -> (trees : List Y.Node | measure trees) -> List String .
drawAll style units trees = case trees of [] -> [] | tree :: rest -> draw style units tree :: drawAll style units rest.

draw : Style -> Bool -> (tree : Y.Node | measure tree) -> String .
draw style units tree = case tree of
    Y.Text text -> text
  | Y.Node "name" _ _ -> (if units then upright (spelled tree) else name (spelled tree))
  | Y.Node "qualified" _ _ -> upright (spelled tree)
  | Y.Node "number" [Y.Text text] _ -> literalNumber text
  | Y.Node "group" [inner] _ -> parentheses (draw style units inner)
  | Y.Node "list" items _ -> delimited "[" "]" (String.join ", " (drawAll style units items))
  | Y.Node "set" items _ -> delimited "\\\{" "\\\}" (String.join ", " (drawAll style units items))
  | Y.Node "tuple" items _ -> parentheses (String.join ", " (drawAll style units items))
  | Y.Node "index" [base, Y.Text index] _ ->
      # A second subscript must not become an invalid TeX double subscript.
      single = List.has (kindOf base) ["name","qualified","number","group","list","tuple","set"];
      drawn = draw style units base;
      indexed (if single then drawn else parentheses drawn) index
  | Y.Node "prime" [base] _ -> "{draw style units base}'"
  | Y.Node "vec" [base] _ -> marked style "vec" False base
  | Y.Node "mat" [base] _ -> marked style "mat" False base
  | Y.Node "unit" [inner] _ -> macro "underline" (draw style True inner)
  | Y.Node "quantity" [value, unit] _ -> "{draw style units value}\\,{draw style units unit}"
  | Y.Node "call" (function :: args) _ ->
      drawn = drawAll style units args;
      special = case function of
          Y.Node "name" [Y.Text "sqrt"] _ -> (case args of
              [Y.Node "name" _ _] -> macro "sqrt" (String.join "" drawn)
            | [Y.Node "number" _ _] -> macro "sqrt" (String.join "" drawn)
            | _ -> "")
        | Y.Node "name" [Y.Text "est"] _ -> (case args of [value] -> estimated style value | _ -> "")
        | _ -> "";
      label = callee function;
      if special != "" then special
      else (if label == "" then draw style False function else label) + parentheses (String.join ", " drawn)
  # Show the scope of negation explicitly, in either precedence profile.
  | Y.Node "unary" [Y.Text "not", value] _ ->
      drawn = draw style units value;
      "\\neg {if kindOf value == "group" then drawn else parentheses drawn}"
  | Y.Node "unary" [Y.Text op, value] _ -> op + draw style units value
  | Y.Node "binary" [Y.Text "^", base, exponent] _ ->
      drawn = draw style units base;
      # TeX primes are superscripts too; prevent double superscripts.
      safe = if kindOf base == "prime" then parentheses drawn else drawn;
      "{safe}^\{{case exponent of Y.Node "group" [inner] _ -> draw style units inner | _ -> draw style units exponent}\}"
  | Y.Node "binary" [Y.Text op, left, right] _ ->
      fractions = case style of Style shown _ -> shown;
      above = draw style units left;
      below = draw style units right;
      if op == "/" and fractions and not units then macro "frac" above + "\{{below}\}" else above + operator op + below
  | Y.Node "relation" (first :: parts) _ -> draw style units first + related style units (kindOf first == "mat") parts
  | Y.Node "quantifier" [Y.Text op, variable, domain, body] _ ->
      "\\{op} {draw style units variable}\\in {draw style units domain}: {draw style units body}"
  | Y.Node "declaration" parts _ ->
      drawn = drawAll style units parts;
      count = List.len drawn - 1;
      "{String.join ", " (List.take count drawn)}: {String.join "" (List.drop count drawn)}"
  | Y.Node "let" [left, right] _ -> "\\text\{let \}{draw style units left}={draw style units right}"
  | Y.Node kind (first :: _) _ ->
      # assume, given, diff, prove and use; `block` shows what is inside them
      "\\text\{{if kind == "diff" then "diff wrt" else kind} \}{draw style units first}"
  | Y.Node kind _ _ -> error "neomath: no LaTeX for '{kind}'".

# the rest of a relation chain; `matrix` says the operand before is an explicitly marked matrix
related : Style -> Bool -> Bool -> (parts : List Y.Node | measure parts) -> String .
related style units matrix parts = case parts of
    Y.Text op :: right :: rest ->
      drawn = if matrix and op == "=" and rectangular right then bracketed style right else draw style units right;
      operator op + drawn + related style units (kindOf right == "mat") rest
  | _ -> "".

# Only an explicitly marked matrix's rectangular nested-list RHS
# receives matrix typography; arbitrary nested lists stay lists.
rectangular : Y.Node -> Bool .
rectangular tree =
  rows = if kindOf tree == "list" then Y.nodeArgs tree else [];
  width = case rows of row :: _ -> List.len (Y.nodeArgs row) | [] -> 0;
  width > 0 and List.all (fn row -> kindOf row == "list" and List.len (Y.nodeArgs row) == width) rows.
bracketed : Style -> (tree : Y.Node | measure tree) -> String .
bracketed style tree = case tree of
    Y.Node _ rows _ -> "\\begin\{bmatrix\}{String.join " \\\\ " (matrixRows style rows)}\\end\{bmatrix\}"
  | Y.Text text -> text.
matrixRows : Style -> (rows : List Y.Node | measure rows) -> List String .
matrixRows style rows = case rows of
    Y.Node _ cells _ :: rest -> String.join " & " (drawAll style False cells) :: matrixRows style rest
  | _ -> [].

# an `aligned` environment, a line per statement, scopes indented
block : Style -> List Y.Node -> String .
block style nodes = "\\begin\{aligned\}\n{String.join " \\\\\n" (blockRows style 0 nodes)}\n\\end\{aligned\}".
blockRows : Style -> Int -> (nodes : List Y.Node | measure nodes) -> List String .
blockRows style depth nodes = case nodes of
    [] -> []
  | tree :: rest ->
      row = "&{S.repeat depth "\\quad "}{render style tree}";
      inner = case tree of
          Y.Node kind (_ :: children) _ -> (if List.has kind ["assume","given","diff"] then blockRows style (depth + 1) children else [])
        | _ -> [];
      row :: List.append inner (blockRows style depth rest).
