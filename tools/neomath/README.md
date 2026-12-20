# NeoMath reference syntax checker (v0.1)

An isolated, dependency-free Python 3.10+ reference implementation for
[the NeoMath design draft](../../docs/2026-12-17-NEOMATH.md). It is not part
of the FP-RISC compiler, Sol VM, or their build. No libraries are downloaded,
no expressions are executed, and no mathematical statements are proved.

## Run

From the repository root:

```sh
python3 tools/neomath/neomath.py check docs/2026-12-17-NEOMATH.md
python3 tools/neomath/neomath.py render docs/2026-12-17-NEOMATH.md --format latex
python3 tools/neomath/neomath.py render docs/2026-12-17-NEOMATH.md --slash
python3 -m unittest discover -s tools/neomath -v
# Optional: compile the actual emitted LaTeX with pdflatex + amsmath
python3 tools/neomath/check_tex.py
```

Pass `--source` to check/render a raw NeoMath file instead of Markdown.
`--draft-not` enables the **original** §10 precedence for comparison, not
a compatibility mode for arbitrary historical versions.
`check` exits 0 on syntax success, 1 on syntax errors, 2 on file/CLI errors.
`render` checks first and emits LaTeX display fragments only if all blocks
parse. Use a LaTeX document with `amsmath` to include them.

## Architecture and scope

- `syntax.py`: top-level Markdown fence extraction (backticks or tildes;
  matching marker and closing length; optional info-string arguments),
  original document line/column mapping, lexer with comment tokens,
  layout stack, recursive-descent parser, immutable source-spanned AST.
- `latex.py`: deterministic LaTeX from AST, with no context resolution.
- `neomath.py`: check/render command line interface, independent fences and
  source diagnostics (NM001 syntax and NM002 layout).
- `fixtures/*.json`: acceptance, rejection, AST structure and exact LaTeX
  snapshots. `test_conformance.py` also checks the live spec, CLI, layout,
  source positions and §11.1 fixtures.
- `check_tex.py`: optional smoke compilation of the actual renderer output.

Each fence is independent. Ordinary prose, inline LaTeX and other fenced
languages are ignored. A four-backtick Markdown illustration containing a
three-backtick NeoMath example does not accidentally become a live fence.
The extractor handles top-level CommonMark-style fences (opening indentation
up to three spaces), not full Markdown container syntax such as blockquotes
or nested list items. An unclosed selected fence is diagnosed, rather than
silently extending to the end of the document.

Diagnostics retain one-based line and column positions, with exclusive ends
and an actionable repair where appropriate. There is one primary error per
failed fence; other fences are still checked. Lexed comments and full token
spans are retained separately from the AST. Grouping and annotation nodes are
preserved, but this is not yet a lossless concrete-syntax formatter or LSP.

## Document audit and decisions

Baseline: repository HEAD `c1c23b39ce2094b54c1d2a19a09606710249efe7`,
document blob `73f33fd3cf9483482f64ae9a7bc363278f7f64eb`. The baseline was
checked unchanged before editing the specification.

| Finding | Reference checker behavior |
| --- | --- |
| All 36 actual NeoMath fences in the baseline parse. There are 37 fence-start strings, including the nested Markdown illustration. | Check 36 independent blocks. Test the illustrated inner example separately. |
| §8 originally said an assumption could be `assume n > 0.`; §3.2, §4.2, §10 and §11.1 forbid the period. | Reject it at the period. Correct the prose example; retain the original bad input as a regression. |
| §10 originally made `not` an arithmetic unary operator; §15.1 item 1 recommends negating the relation. | Default to `not (x in S)`; the original comparison tree is tested using `--draft-not`. The revised EBNF introduces `Negation` between conjunction and comparison. |
| §3.2's wording denied a terminator character while §10 admitted semicolon. | Keep semicolon separators per EBNF, prefer newlines, and clarify prose. No trailing periods. |
| §15 proposes integer-only ranges and typed quantifiers. | Syntax accepts additive range endpoints, including literals and unresolved expressions. Establishing that the endpoints denote integers is optional semantics; use a named `interval(a,b)` for continuous intervals. Quantifiers retain `in` (e.g. `forall x in Real: p(x)`), not a new colon form. |
| §12 originally typeset `D2` upright on one baseline; recent preference uses derivative order subscripts. | Style numbered derivative calls as `\\mathrm{D}_{2}`; keep the original AST name `D2`. `Dn` is an ordinary named call, not a computed subscript. |

The accepted precedence (tightest to loosest) is postfix, power, unary sign,
product, sum, range, relation chain, logical negation, conjunction,
disjunction, arrow, quantifier. Postfix unit attachment binds to its immediate
atom or grouped expression. The powers are right-associative, multiplication
and division left-associative, and relation chains are retained as chains.

```text
not x in S
  default: Unary(not, Relation(x, in, S))
  original: Relation(Unary(not, x), in, S)

a/b*c  => Binary(*, Binary(/, a, b), c)
-x^2   => Unary(-, Binary(^, x, 2))
```

The EBNF governs recognition, not interpretation. Unknown libraries,
functions and units, `1 = 2`, unscoped primes, casing/shape mismatches, and
dimensionally inconsistent quantities are deliberately accepted.
No implicit multiplication, anonymous functions, nonliteral indices or
noninteger unit exponents are accepted. Syntax and style diagnostics must
remain separate.

## Typography

Renderer defaults: single letters italic, multi-character identifiers
upright, named functions upright, explicit multiplication always
`\\cdot` (including unit products), division using `\\frac` (or `--slash`),
integer subscripts, primes, simple square roots, parenthesized grouping,
and underlined upright units. Scientific literals typeset as a mantissa
times a power of ten. The spelling `pi` is not silently substituted for a
Greek symbol. For example:

| Source | LaTeX fragment |
| --- | --- |
| `vec(p_1)` | `\\overline{p}_{1}` |
| `mat(A_2)` | `\\overline{A}_{2}` |
| `vec(dir)` | `\\overline{\\mathrm{dir}}` |
| `D2(f,x)` | `\\mathrm{D}_{2}\\left(f, x\\right)` |
| `a/b*c` | `\\frac{a}{b}\\cdot c` |
| `5 unit(m/s^2)` | `5\\,\\underline{\\mathrm{m}/\\mathrm{s}^{2}}` |

The overline marks only the identifier, not its index or surrounding
expression. Only explicitly marked occurrences receive overlines;
inference/propagation to unmarked names is intentionally absent. A
rectangular nested list on the RHS of an explicitly marked matrix equation
can be displayed using `bmatrix`; arbitrary nested lists remain lists.
These are presentation choices, not type inference. `sqrt(x+y)` remains
syntactically legal and displays as a named call; `sqrt(x)` uses the root glyph.

## Executed evidence (2026-12-20)

- Baseline audit before the spec edits: **36/36 actual fences accepted**.
- Updated live document: **36/36 fences accepted** in default and original
  `not` modes; no syntax errors. Only the AST fixture establishes the
  difference between the modes.
- **102 unittest tests passed**, Python 3.12.16, including 51 syntax JSON
  cases, 14 AST cases, 24 LaTeX expression snapshots, and 13 test methods
  covering the live specification, 20 §11.1 table rows, original inline
  error, isolated illustrated example, layout/source mapping, scoped
  rendering, and the CLI. The 36 fence checks and 20 table rows are
  subtests, not additional independent unittest counts.
- **10,000 deterministic token-string smoke inputs** run (seed 130):
  113 accepted and 9,887 diagnosed, with no unexpected parser exceptions.
  This tests crash resistance, not grammar correctness of every generated string.
- **TeX smoke compilation succeeded**: 36 spec blocks plus 24 LaTeX
  expressions compiled into a temporary PDF, with zero overfull or
  underfull warnings. pdfTeX 3.141592653-2.6-1.40.26, LaTeX2e 2024-11-01.
  The execution environment required a locally initialized format and font
  map; no TeX dependencies are required for the ordinary unit suite. This
  is a compilation check, not a visual proof of typesetting quality.

### Proposed, not executed

- A second implementation (e.g. Haskell/Megaparsec) with differential AST
  testing, generated valid grammar trees and parse/pretty-print
  round-tripping; randomized valid-program coverage beyond the smoke test.
- Markdown-container-aware extraction and lossless CST/source formatter;
  LSP/diagnostic recovery within a malformed fence.
- Optional, advisory linting (unscoped primes, division-then-product,
  casing, compound roots, nesting); optional project-specific name/type,
  unit, integer-domain, proof or symbolic verification. No semantic
  verification has been performed or is required for syntax conformance.
- Visual review and further renderer fixture profiles (underbrackets,
  vector annotation propagation from reliably resolved context).
- FP-RISC/Sol full test suites and repository CI integration; this checker
  is standalone and their sources/build configurations are unmodified.
