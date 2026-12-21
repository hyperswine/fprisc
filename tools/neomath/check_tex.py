#!/usr/bin/env python3
"""Optional real TeX smoke test (requires pdflatex + amsmath)."""
from pathlib import Path
import json
import shutil
import subprocess
import tempfile

from latex import Renderer
from syntax import extract_fences, parse_lines, parse_source

HERE = Path(__file__).resolve().parent


def main():
    engine = shutil.which("pdflatex")
    if engine is None:
        print("Not executed: pdflatex is unavailable.")
        return 2
    spec = HERE.parent.parent / "docs/2026-12-17-NEOMATH.md"
    fences, errors = extract_fences(spec.read_text())
    if errors:
        raise errors[0]
    styles = ("arrow", "bold", "overline")
    fixtures = json.loads((HERE / "fixtures/latex.json").read_text())
    blocks, expressions = [], []
    for style in styles:
        render = Renderer(vector_style=style)
        blocks.extend(render.block(parse_lines(f.lines)[0]) for f in fences)
        expressions.extend(render.render(parse_source(case["source"])[0]) for case in fixtures)
    source = (r"\documentclass{article}" + "\n" + r"\usepackage{amsmath}" + "\n" +
              r"\begin{document}" + "\n" +
              "\n".join(r"\[" + s + r"\]" for s in blocks + expressions) +
              "\n" + r"\end{document}")
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, "smoke.tex").write_text(source)
        result = subprocess.run([engine, "-no-shell-escape", "-halt-on-error",
                                 "-interaction=nonstopmode", "smoke.tex"],
                                cwd=tmp, capture_output=True, text=True)
        if result.returncode:
            print(result.stdout)
            print(result.stderr)
            return 1
        assert Path(tmp, "smoke.pdf").stat().st_size > 0
        print(f"Compiled {len(blocks)} specification blocks + {len(expressions)} "
              f"LaTeX fixture expressions with pdflatex across {len(styles)} profiles.")
        log = Path(tmp, "smoke.log").read_text(errors="replace")
        print(f"TeX layout warnings: {log.count('Overfull')} overfull, "
              f"{log.count('Underfull')} underfull (not a visual layout test).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
