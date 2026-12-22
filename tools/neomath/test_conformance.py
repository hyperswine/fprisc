"""Run: python3 -m unittest discover -s tools/neomath -v (repo root)."""
from pathlib import Path
import json
import re
from random import Random
import subprocess
import sys
import tempfile
import unittest

from syntax import Diagnostic, extract_fences, parse_lines, parse_source
from latex import Renderer

HERE = Path(__file__).resolve().parent
SPEC = HERE.parent.parent / "docs/2026-12-17-NEOMATH.md"


class Conformance(unittest.TestCase):
    def assertAccept(self, source):
        return parse_source(source)

    def assertReject(self, source, code="NM001", line=None, column=None, message=None):
        with self.assertRaises(Diagnostic) as ctx:
            parse_source(source)
        e = ctx.exception
        self.assertEqual(e.code, code)
        if line is not None:
            self.assertEqual(e.span.line, line)
        if column is not None:
            self.assertEqual(e.span.column, column)
        if message:
            self.assertIn(message, e.message)
        return e

    def test_document_fences(self):
        blocks, errors = extract_fences(SPEC.read_text())
        self.assertFalse(errors)
        self.assertGreaterEqual(len(blocks), 36)
        for block in blocks:
            with self.subTest(opening_line=block.opening_line):
                parse_lines(block.lines)

    def test_spec_table(self):
        """Execute the document's §11.1 examples, including prose-described layout."""
        section = SPEC.read_text().split("### 11.1 Required syntax checks", 1)[1].split("### 11.2", 1)[0]
        rows = [line for line in section.splitlines() if line.startswith("|")]
        cases = []
        for row in rows[2:]:
            input_cell, expected = [cell.strip() for cell in row.strip("|").split("|")]
            if input_cell == "Leading tab in indentation":
                source = "\tx"
            else:
                source = re.match(r"`([^`]+)`", input_cell)[1]
                if "followed by an indented" in input_cell:
                    source += "\n  x = 2"
            cases.append((source, expected.startswith("Accept")))
        self.assertEqual(len(cases), 20)
        for source, accept in cases:
            with self.subTest(source=source):
                if accept:
                    self.assertAccept(source)
                else:
                    with self.assertRaises(Diagnostic):
                        parse_source(source)

    def test_original_inline_period(self):
        self.assertReject("assume n > 0.", line=1, column=13, message="period")
        self.assertAccept("assume n > 0")
        self.assertIn("`assume n > 0`.", SPEC.read_text())

    def test_embedded_markdown_example(self):
        """The illustrative inner example is tested deliberately, not extracted by default."""
        m = re.search(r"````markdown\n(.*?)\n````", SPEC.read_text(), flags=re.S)
        self.assertIsNotNone(m)
        blocks, errors = extract_fences(m[1])
        self.assertFalse(errors)
        self.assertEqual(len(blocks), 1)
        parse_lines(blocks[0].lines)

    def test_old_not_precedence(self):
        self.assertEqual(parse_source("not x in S", draft_not=True)[0].shape(),
                         ["relation", ["unary", "not", ["name", "x"]], "in", ["name", "S"]])
        self.assertEqual(parse_source("not x in S")[0].shape(),
                         ["unary", "not", ["relation", ["name", "x"], "in", ["name", "S"]]])
        # The old explicit-parentheses spelling stays valid in both modes.
        self.assertEqual(parse_source("not (x in S)", draft_not=True)[0].shape(),
                         parse_source("not (x in S)")[0].shape())

    def test_fence_extraction(self):
        md = """Prose.
````markdown
```neomath
2 x
```
````
```python
```neomath
```
  ~~~neomath example
  assume n > 0
    x = 1
  ~~~~
```neomath
x = 3
`````
```NEOMATH
2 x
```
"""
        blocks, errors = extract_fences(md)
        self.assertFalse(errors)
        self.assertEqual([b.opening_line for b in blocks], [10, 14])
        self.assertEqual(blocks[0].lines[1].text, "  x = 1")
        n = parse_lines(blocks[0].lines)[0][0]
        self.assertEqual((n.span.line, n.span.column), (11, 3))
        self.assertEqual((n.args[1].span.line, n.args[1].span.column), (12, 5))

    def test_unclosed_fence(self):
        blocks, errors = extract_fences("intro\n  ```neomath\nx = 1\n~~~\n")
        self.assertFalse(blocks)
        self.assertEqual(len(errors), 1)
        self.assertEqual((errors[0].span.line, errors[0].span.column), (2, 3))
        self.assertIn("unclosed", errors[0].message)

    def test_source_mapped_diagnostic(self):
        blocks, _ = extract_fences("intro\n  ```neomath\n  x = 1.\n  ```\n")
        with self.assertRaises(Diagnostic) as ctx:
            parse_lines(blocks[0].lines)
        e = ctx.exception
        self.assertEqual((e.span.line, e.span.column, e.span.end_column), (3, 8, 9))
        self.assertEqual(e.format("doc.md"),
                         "doc.md:3:8: error NM001: A period is not a statement terminator; dots belong inside numbers or qualified names. Help: Remove the period, or complete the number or qualified name.")

    def test_comment_spans(self):
        blocks, _ = extract_fences("  ```neomath\n  # note\n  x=1 # after\n  ```")
        nodes, lexed = parse_lines(blocks[0].lines)
        self.assertEqual([t.text for t in lexed.comments], ["# note", "# after"])
        self.assertEqual([(t.span.line, t.span.column) for t in lexed.comments], [(2, 3), (3, 7)])
        self.assertEqual(nodes[0].span.line, 3)

    def test_scopes(self):
        nodes = parse_source("assume p\n  given x : Real\n    diff wrt x\n      f' = 1\n  y = 3\nz = 4")
        self.assertEqual(len(nodes), 2)
        self.assertEqual(nodes[0].kind, "assume")
        self.assertEqual(nodes[0].args[1].kind, "given")
        self.assertEqual(nodes[0].args[1].args[1].kind, "diff")
        self.assertEqual(nodes[0].args[2].kind, "relation")
        self.assertEqual(nodes[1].kind, "relation")

    def test_seeded_token_smoke(self):
        """Crash smoke test, not a grammar oracle or proof of completeness."""
        rng = Random(130)
        alphabet = ["x", "1", "unit", "vec", "not", "in", "assume", "(", ")",
                    "[", "]", "{", "}", "_", ".", "..", "^", ":", "=", ",",
                    ";", "\n", " ", "\t", "+", "*", "'", "->"]
        accepted = rejected = 0
        for _ in range(10_000):
            source = "".join(rng.choices(alphabet, k=rng.randrange(1, 30)))
            try:
                parse_source(source)
                accepted += 1
            except Diagnostic:
                rejected += 1
        self.assertEqual(accepted + rejected, 10_000)
        self.assertGreater(accepted, 0)
        self.assertGreater(rejected, 0)

    def test_scoped_rendering(self):
        nodes = parse_source("diff wrt x\n  f'=D2(f,x)\nvec(p_1)=vec(v)*2")
        expected = ("\\begin{aligned}\n"
                    "&\\text{diff wrt }x \\\\\n"
                    "&\\quad f'=D_{2}\\left(f, x\\right) \\\\\n"
                    "&\\vec{p}_{1}=\\vec{v}\\cdot 2\n"
                    "\\end{aligned}")
        self.assertEqual(Renderer().block(nodes), expected)

    def test_document_profile(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "doc.md"
            path.write_text("<!-- neomath: vectors=bold -->\n# Using boldface vectors and matrices\n"
                            "```neomath\nvec(v)=mat(A)*vec(p_1)\n```\n")
            cmd = [sys.executable, str(HERE / "neomath.py"), "render", str(path)]
            result = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn(r"\mathbf{v}=\mathbf{A}\cdot \mathbf{p}_{1}", result.stdout)
            result = subprocess.run(cmd + ["--vector-style", "arrow"], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn(r"\vec{v}=\mathbf{A}\cdot \vec{p}_{1}", result.stdout)

    def test_profiles_preserve_ast(self):
        node = parse_source("est(vec(v_1))=mat(A)*vec(p)")[0]
        before = node.shape()
        for style in ("arrow", "bold", "overline"):
            Renderer(vector_style=style).render(node)
            self.assertEqual(node.shape(), before)

    def test_cli(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "doc.md"
            path.write_text("```neomath\n1.\n```\n\n```neomath\n2 x\n```")
            cmd = [sys.executable, str(HERE / "neomath.py")]
            result = subprocess.run(cmd + ["check", str(path)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertIn(":2:2: error NM001", result.stderr)
            self.assertIn(":6:3: error NM001", result.stderr)
            path.write_text("```neomath\n1 = 2\nunknown(x)\n```")
            result = subprocess.run(cmd + ["check", str(path)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn("1 block(s) checked", result.stdout)
            result = subprocess.run(cmd + ["render", str(path)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn(r"\mathit{unknown}", result.stdout)
            result = subprocess.run(cmd + ["check", str(path / 'missing')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)


# Each fixture is a separately counted unittest, not a subtest hidden in a count.
def make_fixture(case):
    def test(self):
        source = case["source"]
        if "error" in case:
            code, line, col, message = case["error"]
            self.assertReject(source, code, line, col, message)
        else:
            nodes = self.assertAccept(source)
            if "ast" in case:
                self.assertEqual([n.shape() for n in nodes], case["ast"])
            if "latex" in case:
                self.assertEqual(Renderer().render(nodes[0]), case["latex"])
            for profile in ("bold", "overline"):
                if profile in case:
                    self.assertEqual(Renderer(vector_style=profile).render(nodes[0]), case[profile])
            if "slash" in case:
                self.assertEqual(Renderer(fractions=False).render(nodes[0]), case["slash"])
    return test


for path in sorted((HERE / "fixtures").glob("*.json")):
    for case in json.loads(path.read_text()):
        setattr(Conformance, f"test_{path.stem}_{case['name']}", make_fixture(case))


if __name__ == "__main__":
    unittest.main()
