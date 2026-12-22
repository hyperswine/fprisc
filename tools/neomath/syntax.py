"""Standalone NeoMath v0.1 reference syntax; no name resolution or evaluation."""
from __future__ import annotations

from dataclasses import dataclass
import re
from typing import Iterable


@dataclass(frozen=True)
class Span:
    line: int
    column: int
    end_line: int
    end_column: int

    def through(self, other: Span) -> Span:
        return Span(self.line, self.column, other.end_line, other.end_column)


@dataclass(frozen=True)
class Token:
    kind: str
    text: str
    span: Span


class Diagnostic(Exception):
    def __init__(self, code: str, span: Span, message: str, repair: str = ""):
        super().__init__(message)
        self.code, self.span, self.message, self.repair = code, span, message, repair

    def format(self, filename: str) -> str:
        suffix = f" Help: {self.repair}" if self.repair else ""
        return (f"{filename}:{self.span.line}:{self.span.column}: "
                f"error {self.code}: {self.message}{suffix}")


@dataclass(frozen=True)
class SourceLine:
    text: str
    number: int
    offset: int = 0  # Markdown fence indentation stripped from this line.


@dataclass(frozen=True)
class Fence:
    opening_line: int
    lines: tuple[SourceLine, ...]


# CommonMark-style top-level fences: up to 3 spaces; matching character and
# closing length >= opening length. Track *all* fences, not just NeoMath.
FENCE_OPEN = re.compile(r"^( {0,3})(`{3,}|~{3,})(.*)$")


def extract_fences(markdown: str) -> tuple[list[Fence], list[Diagnostic]]:
    fences: list[Fence] = []
    errors: list[Diagnostic] = []
    active = None
    content: list[SourceLine] = []
    for number, line in enumerate(markdown.splitlines(), 1):
        if active is None:
            m = FENCE_OPEN.match(line)
            if not m:
                continue
            indent, marker, info = m.groups()
            if marker[0] == "`" and "`" in info:
                continue
            words = info.split()
            active = (number, len(indent), marker, bool(words and words[0] == "neomath"))
            content = []
        else:
            start, indent, marker, selected = active
            if re.fullmatch(r" {0,3}" + re.escape(marker[0]) +
                            "{" + str(len(marker)) + r",}[ \t]*", line):
                if selected:
                    fences.append(Fence(start, tuple(content)))
                active = None
            elif selected:
                stripped = min(indent, len(line) - len(line.lstrip(" ")))
                content.append(SourceLine(line[stripped:], number, stripped))
    if active is not None and active[3]:
        start, indent, marker, _ = active
        errors.append(Diagnostic("NM001", Span(start, indent + 1, start,
                                               indent + len(marker) + 1),
                                 "I found an unclosed NeoMath fence.",
                                 "Close it with the matching fence marker."))
    return fences, errors


WORDS = set("assume use let prove given diff wrt where and or not in forall exists unit vec mat".split())
NUMBER = re.compile(r"[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?")
IDENT = re.compile(r"[A-Za-z](?:[A-Za-z0-9]|_[A-Za-z])*")
OPERATORS = ("..", "->", "!=", "<=", ">=", "=", "<", ">", "+", "-", "*", "/", "^", ".", "_", "'", "(", ")", "[", "]", "{", "}", ",", ":", ";")
CONTINUE = set(".. -> != <= >= = < > + - * / ^ and or in".split())
CLOSE = {"(": ")", "[": "]", "{": "}"}


@dataclass
class Lexed:
    tokens: list[Token]
    comments: list[Token]


def lex(lines: Iterable[SourceLine]) -> Lexed:
    tokens: list[Token] = []
    comments: list[Token] = []
    indents = [0]
    delimiters: list[Token] = []
    continued = False
    eof = Span(1, 1, 1, 1)
    for src in lines:
        line = src.text
        def span(start: int, end: int) -> Span:
            return Span(src.number, src.offset + start + 1,
                        src.number, src.offset + end + 1)
        eof = span(len(line), len(line))
        leading = len(line) - len(line.lstrip(" \t"))
        if not delimiters and "\t" in line[:leading]:
            i = line.index("\t")
            raise Diagnostic("NM002", span(i, i+1), "I found a tab in leading indentation.",
                             "Use spaces for indentation.")
        if not line[leading:] or line[leading:].startswith("#"):
            if line[leading:].startswith("#"):
                comments.append(Token("COMMENT", line[leading:], span(leading, len(line))))
            continue
        if not delimiters and not continued:
            if leading > indents[-1]:
                indents.append(leading)
                tokens.append(Token("INDENT", "", span(0, leading)))
            elif leading < indents[-1]:
                if leading not in indents:
                    raise Diagnostic("NM002", span(0, max(1, leading)),
                                     "This dedent does not match an open indentation level.",
                                     "Align the statement with an enclosing block.")
                while leading < indents[-1]:
                    indents.pop()
                    tokens.append(Token("DEDENT", "", span(leading, leading)))
        i = leading
        row_tokens = []
        while i < len(line):
            c = line[i]
            if c in " \t":
                i += 1
                continue
            if c == "#":
                comments.append(Token("COMMENT", line[i:], span(i, len(line))))
                break
            if line.startswith("=>", i):
                raise Diagnostic("NM001", span(i, i+2), "NeoMath has no anonymous functions.",
                                 "Define a named function on a separate line.")
            m = NUMBER.match(line, i)
            kind = "NUMBER"
            if not m:
                m = IDENT.match(line, i)
                kind = "NAME"
            if m:
                value = m.group()
                if value in WORDS:
                    kind = value
            else:
                value = next((op for op in OPERATORS if line.startswith(op, i)), None)
                if value is None:
                    raise Diagnostic("NM001", span(i, i+1), f"I do not recognize {c!r}.")
                kind = value
            t = Token(kind, value, span(i, i+len(value)))
            i += len(value)
            if kind in CLOSE:
                delimiters.append(t)
            elif kind in CLOSE.values():
                if not delimiters or CLOSE[delimiters[-1].kind] != kind:
                    expected = CLOSE[delimiters[-1].kind] if delimiters else None
                    raise Diagnostic("NM001", t.span, f"Unexpected closing delimiter {kind!r}.",
                                     f"Use {expected!r} instead." if expected else "Remove this delimiter.")
                delimiters.pop()
            row_tokens.append(t)
        tokens.extend(row_tokens)
        continued = bool(row_tokens and row_tokens[-1].kind in CONTINUE)
        if not delimiters and not continued:
            tokens.append(Token("NEWLINE", "", eof))
    if delimiters:
        t = delimiters[-1]
        raise Diagnostic("NM001", t.span, f"I found an unclosed {t.kind!r}.",
                         f"Add a matching {CLOSE[t.kind]!r}.")
    while len(indents) > 1:
        indents.pop()
        tokens.append(Token("DEDENT", "", eof))
    tokens.append(Token("EOF", "", eof))
    return Lexed(tokens, comments)


@dataclass(frozen=True)
class Node:
    kind: str
    args: tuple
    span: Span

    def shape(self):
        """Stable semantic-neutral structural fixture; excludes source positions."""
        return [self.kind, *(a.shape() if isinstance(a, Node) else a for a in self.args)]


REL = {"=", "!=", "<", "<=", ">", ">=", "in"}
SCOPING = {"assume", "given", "diff"}


class Parser:
    def __init__(self, tokens: list[Token], *, draft_not: bool = False):
        self.tokens, self.i, self.draft_not = tokens, 0, draft_not

    @property
    def current(self):
        return self.tokens[self.i]

    def at(self, *kinds):
        return self.current.kind in kinds

    def take(self):
        t = self.current
        self.i += 1
        return t

    def accept(self, kind):
        return self.take() if self.at(kind) else None

    def fail(self, message, repair="", code="NM001", token=None):
        t = token or self.current
        raise Diagnostic(code, t.span, message, repair)

    def expect(self, kind):
        if not self.at(kind):
            if self.at("."):
                self.period()
            self.fail(f"I expected {kind!r}, but found {self.current.text or self.current.kind!r}.")
        return self.take()

    def period(self):
        self.fail("A period is not a statement terminator; dots belong inside numbers or qualified names.",
                  "Remove the period, or complete the number or qualified name.")

    def node(self, kind, start, *args):
        return Node(kind, args, start.through(self.tokens[self.i-1].span))

    def parse(self):
        result = self.block("EOF")
        self.expect("EOF")
        return result

    def block(self, stop):
        statements = []
        while not self.at(stop):
            if self.at("NEWLINE", ";"):
                self.take()
                continue
            if self.at("INDENT"):
                self.fail("Unexpected indent. Only assume, given and diff wrt can open a block.",
                          "Dedent this statement.", "NM002")
            if self.at("DEDENT", "EOF"):
                self.fail("Unexpected end of block.")
            stmt = self.statement()
            if self.at("."):
                self.period()
            if not self.at("NEWLINE", ";", stop):
                if self.at("NAME", "NUMBER", "vec", "mat", "[", "{"):
                    self.fail("I expected an operator or statement ending, not an adjacent expression.",
                              "Insert an explicit operator such as '*', or start a new statement.")
                self.fail("I expected a newline or statement ending.")
            newline = self.accept("NEWLINE")
            if newline and self.at("INDENT"):
                if stmt.kind not in SCOPING:
                    self.fail("Unexpected indent. Only assume, given and diff wrt can open a block.",
                              "Dedent this statement.", "NM002")
                self.take()
                children = self.block("DEDENT")
                self.expect("DEDENT")
                stmt = self.node(stmt.kind, stmt.span, *stmt.args, *children)
            elif not newline:
                self.accept(";")
            statements.append(stmt)
        return tuple(statements)

    def statement(self):
        start = self.current.span
        if self.at("assume", "prove"):
            op = self.take().kind
            return self.node(op, start, self.expr())
        if self.accept("given"):
            return self.node("given", start, self.declaration_or_expr())
        if self.accept("diff"):
            self.expect("wrt")
            return self.node("diff", start, self.name())
        if self.accept("use"):
            name = self.qualified()
            if self.at("("):
                name = self.call(name)
            return self.node("use", start, name)
        if self.accept("let"):
            target = self.target()
            if self.accept("("):
                params = []
                if not self.at(")"):
                    params.append(self.name())
                    while self.accept(","):
                        params.append(self.name())
                self.expect(")")
                target = self.node("call", target.span, target, *params)
            self.expect("=")
            return self.node("let", start, target, self.expr())
        return self.declaration_or_expr()

    def declaration_or_expr(self):
        saved = self.i
        try:
            targets = [self.target()]
            while self.accept(","):
                targets.append(self.target())
        except Diagnostic:
            self.i = saved
            return self.expr()
        if self.accept(":"):
            return self.node("declaration", targets[0].span, *targets, self.expr())
        self.i = saved
        return self.expr()

    def expr(self):
        if self.at("forall", "exists"):
            t = self.take()
            name = self.name()
            self.expect("in")
            domain = self.range()
            self.expect(":")
            return self.node("quantifier", t.span, t.kind, name, domain, self.expr())
        return self.arrow()

    def chain(self, operand, ops):
        left = operand()
        while self.current.kind in ops:
            op = self.take().kind
            right = operand()
            left = self.node("binary", left.span, op, left, right)
        return left

    def arrow(self):
        left = self.disjunction()
        if self.accept("->"):
            return self.node("binary", left.span, "->", left, self.arrow())
        return left

    def disjunction(self):
        return self.chain(self.conjunction, {"or"})

    def conjunction(self):
        return self.chain(self.negation, {"and"})

    def negation(self):
        if not self.draft_not and (t := self.accept("not")):
            return self.node("unary", t.span, "not", self.negation())
        return self.comparison()

    def comparison(self):
        left = self.range()
        parts = [left]
        while self.current.kind in REL:
            parts.extend((self.take().kind, self.range()))
        return self.node("relation", left.span, *parts) if len(parts) > 1 else left

    def range(self):
        left = self.additive()
        if self.accept(".."):
            return self.node("binary", left.span, "..", left, self.additive())
        return left

    def additive(self):
        return self.chain(self.product, {"+", "-"})

    def product(self):
        return self.chain(self.unary, {"*", "/"})

    def unary(self):
        if self.at("+", "-") or (self.draft_not and self.at("not")):
            t = self.take()
            return self.node("unary", t.span, t.kind, self.unary())
        return self.power()

    def power(self):
        left = self.postfix()
        if self.accept("^"):
            return self.node("binary", left.span, "^", left, self.unary())
        return left

    def name(self):
        t = self.expect("NAME")
        return self.node("name", t.span, t.text)

    @staticmethod
    def adjacent(a: Span, b: Span):
        return (a.end_line, a.end_column) == (b.line, b.column)

    def qualified(self):
        first = self.name()
        parts = [first.args[0]]
        while self.at("."):
            dot = self.current
            if (not self.adjacent(self.tokens[self.i-1].span, dot.span)
                    or self.tokens[self.i+1].kind != "NAME"
                    or not self.adjacent(dot.span, self.tokens[self.i+1].span)):
                self.period()
            self.take()
            parts.append(self.take().text)
        return self.node("qualified", first.span, *parts) if len(parts) > 1 else first

    def literal_index(self, base):
        t = self.expect("_")
        n = self.current
        if (n.kind != "NUMBER" or not n.text.isascii() or not n.text.isdecimal()
                or not self.adjacent(base.span, t.span) or not self.adjacent(t.span, n.span)):
            self.fail("A subscript must be an adjacent nonnegative integer.",
                      "Use x_1 or index(x, expression).", token=t)
        self.take()
        return self.node("index", base.span, base, n.text)

    def target(self):
        if self.at("vec", "mat"):
            return self.marker()
        name = self.name()
        return self.literal_index(name) if self.at("_") else name

    def marker(self):
        t = self.take()
        self.expect("(")
        name = self.name()
        if self.at("_"):
            name = self.literal_index(name)
        self.expect(")")
        return self.node(t.kind, t.span, name)

    def call(self, base):
        self.expect("(")
        args = self.items(")")
        return self.node("call", base.span, base, *args)

    def items(self, end, *, nonempty=False):
        items = []
        if nonempty or not self.at(end):
            items.append(self.expr())
            while self.accept(","):
                items.append(self.expr())
        self.expect(end)
        return items

    def postfix(self):
        base = self.primary()
        while self.at("(", "_", "'"):
            if self.at("("):
                base = self.call(base)
            elif self.at("_"):
                base = self.literal_index(base)
            else:
                self.take()
                base = self.node("prime", base.span, base)
        if self.at("unit"):
            unit = self.unit()
            base = self.node("quantity", base.span, base, unit)
        return base

    def primary(self):
        t = self.current
        if self.at("NUMBER"):
            self.take()
            return self.node("number", t.span, t.text)
        if self.at("NAME"):
            return self.qualified()
        if self.at("vec", "mat"):
            return self.marker()
        if self.at("unit"):
            return self.unit()
        if self.at("(", "[", "{"):
            self.take()
            end = CLOSE[t.kind]
            items = self.items(end, nonempty=t.kind == "(")
            kind = {"(": "group" if len(items) == 1 else "tuple",
                    "[": "list", "{": "set"}[t.kind]
            return self.node(kind, t.span, *items)
        if self.at("."):
            self.period()
        self.fail(f"I expected an expression, but found {t.text or t.kind!r}.",
                  "Supply an expression.")

    def unit(self):
        t = self.expect("unit")
        self.expect("(")
        expr = self.unit_expr()
        self.expect(")")
        return self.node("unit", t.span, expr)

    def unit_expr(self):
        return self.chain(self.unit_factor, {"*", "/"})

    def unit_factor(self):
        t = self.current
        if self.at("NAME"):
            factor = self.name()
        elif self.at("NUMBER") and t.text == "1":
            self.take()
            factor = self.node("number", t.span, "1")
        elif self.accept("("):
            inner = self.unit_expr()
            self.expect(")")
            factor = self.node("group", t.span, inner)
        else:
            self.fail("I expected a unit name, 1, or a parenthesized unit expression.")
        if self.accept("^"):
            sign = self.take().text if self.at("+", "-") else ""
            n = self.current
            if n.kind != "NUMBER" or not n.text.isdecimal():
                self.fail("A unit exponent must be an integer.", "Use an integer power such as s^-2.")
            self.take()
            exponent = self.node("number", n.span, sign + n.text)
            factor = self.node("binary", factor.span, "^", factor, exponent)
        return factor


def parse_lines(lines: Iterable[SourceLine], *, draft_not: bool = False):
    lexed = lex(lines)
    return Parser(lexed.tokens, draft_not=draft_not).parse(), lexed


def parse_source(source: str, *, draft_not: bool = False):
    return parse_lines((SourceLine(line, i) for i, line in enumerate(source.splitlines(), 1)),
                       draft_not=draft_not)[0]
