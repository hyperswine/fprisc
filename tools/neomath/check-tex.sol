# Optional real TeX smoke test (requires pdflatex + amsmath). Run from the repository root:
#   fpr sol tools/neomath/check-tex.sol
# Exits 0 when everything compiles, 1 when TeX refuses it, 2 when there is no pdflatex.
Y = use "syntax".
X = use "latex".
J = use "std/jsondoc".
S = use "std/string".

parsed result = case result of Ok nodes -> nodes | Err why -> error (Y.formatDiagnostic "neomath" why).
styles = [X.Style True X.Arrow, X.Style True X.Bold, X.Style True X.Overline].

specificationBlocks = (fences, errors) = Y.extractFences (readPath "docs/2026-12-17-NEOMATH.md");
  _ = List.map (fn why -> error (Y.formatDiagnostic "docs/2026-12-17-NEOMATH.md" why)) errors;
  List.map (fn fence -> case fence of Y.Fence _ lines -> (nodes, _) = parsed (Y.parseLines Y.Standard lines); nodes) fences.
fixtureExpressions = case unwrap (J.parse (readPath "tools/neomath/fixtures/latex.json")) of
    J.JArr cases -> List.map (fn fixture -> case J.get "source" fixture of
        Ok (J.JStr source) -> List.take 1 (parsed (Y.parseSource Y.Standard source))
      | _ -> error "fixtures/latex.json: a case has no source") cases
  | _ -> error "fixtures/latex.json is not a list".

document blocks expressions =
  shown = List.concat (List.map (fn style -> List.map (X.block style) blocks) styles)
    + List.concat (List.map (fn style -> List.map (X.render style) (List.concat expressions)) styles);
  "\\documentclass\{article\}\n\\usepackage\{amsmath\}\n\\begin\{document\}\n{String.join "\n" (List.map (fn body -> "\\[{body}\\]") shown)}\n\\end\{document\}\n".

save path text = (result, rest) = Stream.writeChunk (unwrap (Utf8.encode text)) (unwrap (Stream.openWrite path 65536));
  _ = unwrap (Stream.closeWrite rest); unwrap result.

compile Unit =
  folder = tempDir "neomath-tex";
  blocks = specificationBlocks;
  expressions = fixtureExpressions;
  _ = save "{folder}/smoke.tex" (document blocks expressions);
  case Proc.runNow (ProcessSpec ["pdflatex","-no-shell-escape","-halt-on-error","-interaction=nonstopmode","smoke.tex"] folder [] "" 120000) of
      Err _ -> _ = print "Not executed: pdflatex is unavailable."; 2
    | Ok (ProcessResult code out err) ->
        if code != 0 then _ = print "{out}{err}"; 1
        else
          _ = print "Compiled {3 * List.len blocks} specification blocks + {3 * List.len expressions} LaTeX fixture expressions with pdflatex across 3 profiles.";
          _ = print "TeX layout warnings: {S.count "Overfull" out} overfull, {S.count "Underfull" out} underfull (not a visual layout test).";
          0.

>! Script.exit (compile Unit).
