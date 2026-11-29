"""Conservative whole-answer normalization for private exact/numeric tasks only."""
from __future__ import annotations

import ast
from decimal import Decimal
from fractions import Fraction
import json
from pathlib import Path
import re


def _whole_braces(text: str) -> bool:
    depth = 0
    for index, character in enumerate(text):
        depth += (character == '{') - (character == '}')
        if depth < 0 or (depth == 0 and index != len(text) - 1):
            return False
    return bool(text) and text[0] == '{' and depth == 0


def normalize(text: str) -> str:
    """Peel complete presentation wrappers without extracting answer content.

    Ignore a single final period, or a single !/? on alphabetic natural-language
    answers of at least two letters. Keep repeated punctuation, factorials,
    mathematical delimiters and internal punctuation (including , ; :). LaTeX
    spacing commands \\, \\! \\; \\: \\quad and \\qquad become whitespace only
    inside complete \\(…\\), \\[…\\], $…$ or $$…$$ wrappers, never token deletion.
    """
    text = text.strip()
    while text:
        previous = text
        # Keep factorials, ellipses, decimal content and internal punctuation;
        # !/? are sentence endings only on the restricted word form below.
        if text.endswith('.') and text[-2:-1] not in ('.', '!', '?'):
            text = text[:-1].rstrip()
        elif (text[-1:] in ('!', '?')
              and re.fullmatch(r"[A-Za-z]+(?:[ '-][A-Za-z]+)*", text[:-1])
              and re.search(r'[A-Za-z]{2}', text[:-1])):
            text = text[:-1].rstrip()
        for left, right in ((r'\(', r'\)'), (r'\[', r'\]'), ('$$', '$$'),
                            ('$', '$'), ('***', '***'), ('___', '___'),
                            ('**', '**'), ('__', '__'), ('*', '*'), ('_', '_')):
            if len(text) > len(left) + len(right) and text.startswith(left) and text.endswith(right):
                inner = text[len(left):-len(right)]
                # Reject disjoint wrappers around multiple answers/expressions.
                if left not in inner and right not in inner:
                    if left in (r'\(', r'\[', '$$', '$'):
                        inner = re.sub(r'\\(?:[,!;:]|quad\b|qquad\b)', ' ', inner)
                    text = inner.strip()
                    break
        if text.startswith(r'\boxed') and _whole_braces(text[6:].strip()):
            text = text[6:].strip()[1:-1].strip()
        if text == previous:
            break
    # Set braces carry meaning: translate the outer notation, never remove it.
    for left, right in ((r'\left\{', r'\right\}'), (r'\{', r'\}')):
        if text.startswith(left) and text.endswith(right):
            inner = text[len(left):-len(right)]
            if '{' not in inner and '}' not in inner:
                text = '{' + inner + '}'
    if _whole_braces(text):
        text = '{' + re.sub(r'\s*,\s*', ', ', text[1:-1].strip()) + '}'
    return text.casefold()


def number(text: str) -> Fraction | None:
    """Parse bounded decimal/scientific literals, +, -, *, and integer powers.

    No eval, names, calls, division, general grouping, or chained powers. Values
    are rational throughout, including JSON decimals; no float tolerance applies.
    """
    if len(text) > 4096 or '**' in text:
        return None
    text = re.sub(r'\^\{([+-]?\d+)\}', r'^\1', text)
    # Tokenize before removing whitespace so '1 2' cannot become '12'.
    tokens = re.findall(r'(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?|[+*^\-]|\S', text)
    literal = r'(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?'
    if not tokens or len(tokens) > 64 or any(
            not re.fullmatch(literal + r'|[+*^\-]', token) for token in tokens):
        return None
    source = ' '.join(tokens).replace('^', '**')

    def visit(node: ast.AST) -> Fraction:
        if isinstance(node, ast.Constant) and type(node.value) in (int, float):
            value = Decimal(ast.get_source_segment(source, node))
            if not value.is_finite() or abs(value.as_tuple().exponent) > 1000:
                raise ValueError('Numeric literal exceeds limit')
            return Fraction(value)
        if isinstance(node, ast.UnaryOp) and isinstance(node.op, (ast.UAdd, ast.USub)):
            value = visit(node.operand)
            return -value if isinstance(node.op, ast.USub) else value
        if isinstance(node, ast.BinOp) and isinstance(node.op, (ast.Add, ast.Sub, ast.Mult, ast.Pow)):
            left, right = visit(node.left), visit(node.right)
            if isinstance(node.op, ast.Pow):
                if (right.denominator != 1 or abs(right) > 1000
                        or any(isinstance(n, ast.Pow) for n in ast.walk(node.left))
                        or any(isinstance(n, ast.Pow) for n in ast.walk(node.right))):
                    raise ValueError('Unsupported exponent')
                value = left ** int(right)
            elif isinstance(node.op, ast.Mult):
                value = left * right
            elif isinstance(node.op, ast.Add):
                value = left + right
            else:
                value = left - right
            if max(value.numerator.bit_length(), value.denominator.bit_length()) > 20000:
                raise ValueError('Numeric expression exceeds limit')
            return value
        raise ValueError('Unsupported arithmetic')

    try:
        return visit(ast.parse(source, mode='eval').body)
    except (SyntaxError, ValueError, TypeError, OverflowError, ZeroDivisionError):
        return None


def same_text(got: str, wanted: str) -> bool:
    got, wanted = normalize(got), normalize(wanted)
    if got == wanted:
        return True
    target = number(wanted)
    return target is not None and number(got) == target


def _unique_object(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('Duplicate JSON key')
    return result


def grade_private(task: Path, answer: Path, kind: str) -> bool:
    """Keep JSON structure and numeric field types, with exact decimal equality."""
    if kind == 'exact' and (task / 'golden/answer.txt').is_file():
        return same_text(answer.read_text(encoding='utf-8'),
                         (task / 'golden/answer.txt').read_text(encoding='utf-8'))
    if kind != 'numeric':
        raise ValueError('Unsupported private format')
    got = json.loads(answer.read_text(encoding='utf-8'), parse_float=Decimal, object_pairs_hook=_unique_object)
    wanted = json.loads((task / 'golden/answer.json').read_text(encoding='utf-8'), parse_float=Decimal, object_pairs_hook=_unique_object)
    if not isinstance(got, dict) or not isinstance(wanted, dict) or got.keys() != wanted.keys():
        return False
    for key, target in wanted.items():
        values = got[key] if isinstance(target, list) else [got[key]]
        targets = target if isinstance(target, list) else [target]
        if not isinstance(values, list) or len(values) != len(targets):
            return False
        for value, expected in zip(values, targets):
            if type(value) not in (int, Decimal) or type(expected) not in (int, Decimal):
                return False
            if number(str(value).casefold()) is None or number(str(value).casefold()) != number(str(expected).casefold()):
                return False
    return True
