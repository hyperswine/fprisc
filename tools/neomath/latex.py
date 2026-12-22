"""Deterministic LaTeX presentation for the syntax tree (no inferred meaning)."""
from __future__ import annotations

import re
from syntax import Node


def upright(value):
    return r"\mathrm{" + value.replace("_", r"\_") + "}"


def name(value):
    return value if len(value) == 1 else upright(value)


def italic(value):
    return value if len(value) == 1 else r"\mathit{" + value.replace("_", r"\_") + "}"


def bold(value):
    return r"\mathbf{" + value.replace("_", r"\_") + "}"


def parentheses(value):
    return r"\left(" + value + r"\right)"


def indexed(base, index):
    return base + "_{" + index + "}"


OPS = {"*": r"\cdot ", "!=": r"\ne ", "<=": r"\leq ", ">=": r"\geq ",
       "in": r"\in ", "and": r"\land ", "or": r"\lor ", "->": r"\to ",
       "..": ".."}


def literal_number(value):
    match = re.fullmatch(r"(.+)[eE]([+-]?[0-9]+)", value)
    if match:
        mantissa, exponent = match.groups()
        negative = exponent.startswith("-")
        digits = exponent.lstrip("+-").lstrip("0") or "0"
        sign = "-" if negative and digits != "0" else ""
        return mantissa + r"\cdot 10^{" + sign + digits + "}"
    return value


class Renderer:
    def __init__(self, *, fractions=True, vector_style="arrow"):
        if vector_style not in {"arrow", "bold", "overline"}:
            raise ValueError(f"Unknown vector style: {vector_style}")
        self.fractions = fractions
        self.vector_style = vector_style

    def marked(self, kind, base, *, estimate=False):
        # Only the base identifier carries typography; literal indices stay outside.
        if base.kind == "index":
            return indexed(self.marked(kind, base.args[0], estimate=estimate), base.args[1])
        word = base.args[0]
        if kind == "mat" or (kind == "vec" and self.vector_style == "bold"):
            label = bold(word)
        elif kind == "vec":
            accent = (r"\overline" if self.vector_style == "overline" else
                      r"\vec" if len(word) == 1 else r"\overrightarrow")
            label = accent + "{" + name(word) + "}"
        else:
            label = name(word)
        hat = r"\hat" if len(word) == 1 else r"\widehat"
        return hat + "{" + label + "}" if estimate else label

    def estimate(self, value):
        # The named est call is a typesetting convention, not a new AST form.
        if value.kind in {"vec", "mat"}:
            return self.marked(value.kind, value.args[0], estimate=True)
        if value.kind == "name" or (value.kind == "index" and value.args[0].kind == "name"):
            return self.marked(None, value, estimate=True)
        return None  # Keep compound estimates as explicit function calls.

    def callee(self, n):
        if n.kind == "name":
            word = n.args[0]
            if match := re.fullmatch(r"D([0-9]+)", word):
                return indexed("D", match[1])
            return italic(word)
        if n.kind == "qualified":
            return italic(".".join(n.args))
        if n.kind == "index" and n.args[0].kind in {"name", "qualified"}:
            base = n.args[0]
            # Explicit indexing on a name such as D2 must not become D_2_1.
            label = italic(base.args[0]) if base.kind == "name" else self.callee(base)
            return indexed(label, n.args[1])
        if n.kind == "prime":
            return self.callee(n.args[0]) + "'"
        return self.render(n)

    def render(self, n: Node, *, units=False):
        k, a = n.kind, n.args
        def r(child):
            return self.render(child, units=units)
        if k == "name":
            return upright(a[0]) if units else name(a[0])
        if k == "qualified":
            return upright(".".join(a))
        if k == "number":
            return literal_number(a[0])
        if k == "group":
            return parentheses(r(a[0]))
        if k in {"list", "set", "tuple"}:
            left, right = {"list": (r"\left[", r"\right]"),
                           "set": (r"\left\{", r"\right\}"),
                           "tuple": (r"\left(", r"\right)")}[k]
            return left + ", ".join(map(r, a)) + right
        if k == "index":
            base = r(a[0])
            # A second subscript must not become an invalid TeX double subscript.
            if a[0].kind not in {"name", "qualified", "number", "group",
                                 "list", "tuple", "set"}:
                base = parentheses(base)
            return indexed(base, a[1])
        if k == "prime":
            return r(a[0]) + "'"
        if k in {"vec", "mat"}:
            return self.marked(k, a[0])
        if k == "unit":
            return r"\underline{" + self.render(a[0], units=True) + "}"
        if k == "quantity":
            return r(a[0]) + r"\," + r(a[1])
        if k == "call":
            callee, *args = a
            if callee.kind == "name":
                word = callee.args[0]
                if word == "sqrt" and len(args) == 1 and args[0].kind in {"name", "number"}:
                    return r"\sqrt{" + r(args[0]) + "}"
                if word == "est" and len(args) == 1:
                    estimate = self.estimate(args[0])
                    if estimate is not None:
                        return estimate
            label = self.callee(callee)
            return label + parentheses(", ".join(map(r, args)))
        if k == "unary":
            op, value = a
            if op == "not":
                # Show the scope of negation explicitly, in either precedence profile.
                return r"\neg " + (r(value) if value.kind == "group" else parentheses(r(value)))
            return op + r(value)
        if k == "binary":
            op, left, right = a
            if op == "^":
                exponent = right.args[0] if right.kind == "group" else right
                base = r(left)
                # TeX primes are superscripts too; prevent double superscripts.
                if left.kind == "prime":
                    base = parentheses(base)
                return base + "^{" + r(exponent) + "}"
            if op == "/" and self.fractions and not units:
                return r"\frac{" + r(left) + "}{" + r(right) + "}"
            return r(left) + OPS.get(op, op) + r(right)
        if k == "relation":
            parts = [r(a[0])]
            for i in range(1, len(a), 2):
                right = a[i+1]
                if a[i] == "=" and a[i-1].kind == "mat":
                    rendered = self.matrix(right)
                else:
                    rendered = r(right)
                parts.extend((OPS.get(a[i], a[i]), rendered))
            return "".join(parts)
        if k == "quantifier":
            op, var, domain, body = a
            return (r"\forall " if op == "forall" else r"\exists ") + r(var) + r"\in " + r(domain) + ": " + r(body)
        if k == "declaration":
            return ", ".join(map(r, a[:-1])) + ": " + r(a[-1])
        if k == "let":
            return r"\text{let }" + r(a[0]) + "=" + r(a[1])
        if k in {"assume", "given", "diff", "prove", "use"}:
            return r"\text{" + ("diff wrt" if k == "diff" else k) + " }" + r(a[0])
        raise ValueError(f"Unsupported AST node: {k}")

    def matrix(self, n):
        # Only an explicitly marked matrix's rectangular nested-list RHS
        # receives matrix typography; arbitrary nested lists stay lists.
        if n.kind == "list" and n.args and all(row.kind == "list" for row in n.args):
            widths = {len(row.args) for row in n.args}
            if len(widths) == 1 and 0 not in widths:
                rows = [" & ".join(self.render(item) for item in row.args) for row in n.args]
                return r"\begin{bmatrix}" + r" \\ ".join(rows) + r"\end{bmatrix}"
        return self.render(n)

    def block(self, nodes):
        rows = []
        def visit(statements, depth):
            for n in statements:
                rows.append("&" + r"\quad " * depth + self.render(n))
                if n.kind in {"assume", "given", "diff"}:
                    visit(n.args[1:], depth + 1)
        visit(nodes, 0)
        return r"\begin{aligned}" + "\n" + (r" \\" + "\n").join(rows) + "\n" + r"\end{aligned}"
