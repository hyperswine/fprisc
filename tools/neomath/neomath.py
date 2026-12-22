#!/usr/bin/env python3
"""Small CLI; Markdown by default, --source for an isolated raw block."""
import argparse
import re
from pathlib import Path
import sys

from latex import Renderer
from syntax import Diagnostic, extract_fences, parse_lines, SourceLine


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("check", "render"))
    parser.add_argument("file", type=Path)
    parser.add_argument("--source", action="store_true", help="Treat input as raw NeoMath")
    parser.add_argument("--draft-not", action="store_true", help="Compare against literal §10 unary not")
    parser.add_argument("--slash", action="store_true", help="Use slash rather than fraction typography")
    parser.add_argument("--vector-style", choices=("arrow", "bold", "overline"), default=None,
                        help="Override document typography (arrow by default); matrices are always boldface")
    parser.add_argument("--format", choices=("latex",), default="latex")
    args = parser.parse_args(argv)
    try:
        contents = args.file.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as e:
        print(f"{args.file}: {e}", file=sys.stderr)
        return 2
    if args.source:
        blocks = [(1, tuple(SourceLine(line, i) for i, line in enumerate(contents.splitlines(), 1)))]
        errors = []
    else:
        fences, errors = extract_fences(contents)
        blocks = [(f.opening_line, f.lines) for f in fences]
    parsed = []
    for line, lines in blocks:
        try:
            nodes, _ = parse_lines(lines, draft_not=args.draft_not)
            parsed.append((line, nodes))
        except Diagnostic as e:
            errors.append(e)
        except RecursionError:
            # Fail gracefully rather than crashing on very deeply nested input.
            location = lines[0] if lines else SourceLine("", line)
            from syntax import Span
            errors.append(Diagnostic("NM001", Span(location.number, location.offset+1,
                                                  location.number, location.offset+1),
                                     "This input exceeds the reference parser's recursion limit."))
    if errors:
        for diagnostic in sorted(errors, key=lambda e: (e.span.line, e.span.column)):
            print(diagnostic.format(str(args.file)), file=sys.stderr)
        return 1
    if args.command == "check":
        print(f"{args.file}: {len(parsed)} block(s) checked; no syntax errors.")
    else:
        style = args.vector_style
        if style is None and not args.source:
            first = next((line.strip() for line in contents.splitlines() if line.strip()), "")
            setting = re.fullmatch(r"<!--\s*neomath:\s*vectors=([a-z]+)\s*-->", first)
            if setting:
                style = setting[1]
                if style not in {"arrow", "bold", "overline"}:
                    print(f"{args.file}: Unknown NeoMath vector style {style!r}.", file=sys.stderr)
                    return 2
        renderer = Renderer(fractions=not args.slash, vector_style=style or "arrow")
        for line, nodes in parsed:
            print(f"% {args.file.name}:{line}\n\\[\n{renderer.block(nodes)}\n\\]")
    return 0


if __name__ == "__main__":
    sys.exit(main())
