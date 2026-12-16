"""Guard dictation and screen selection against renewed permission dependencies."""

from pathlib import Path
import re

import pytest


STRING_START = re.compile(r'(#*)("""|")')


def swift_code(source):
    """Keep executable Swift, including expressions inside string interpolation."""
    code = []

    def block_comment(i):
        depth = 1
        while i < len(source):
            if source.startswith("/*", i):
                depth += 1
                i += 2
            elif source.startswith("*/", i):
                depth -= 1
                i += 2
                if not depth:
                    return i
            else:
                i += 1
        raise AssertionError("Unterminated Swift block comment")

    def string_literal(match):
        hashes, quotes = match.groups()
        end = quotes + hashes
        escape = "\\" + hashes
        i = match.end()
        while i < len(source):
            if source.startswith(end, i):
                return i + len(end)
            if source.startswith(escape, i):
                i += len(escape)
                if source.startswith("(", i):
                    code.append(" ")
                    i = scan(i + 1, depth=1)
                    continue
            i += 1
        raise AssertionError("Unterminated Swift string")

    def scan(i, depth=0):
        while i < len(source):
            if source.startswith("//", i):
                i = source.find("\n", i)
                if i == -1:
                    break
            elif source.startswith("/*", i):
                i = block_comment(i + 2)
            elif match := STRING_START.match(source, i):
                i = string_literal(match)
            else:
                if depth and source[i] == "(":
                    depth += 1
                elif depth and source[i] == ")":
                    depth -= 1
                    if not depth:
                        return i + 1
                code.append(source[i])
                i += 1
                continue
            code.append(" ")
        if depth:
            raise AssertionError("Unterminated Swift interpolation")

    scan(0)
    return "".join(code)


@pytest.mark.parametrize("literal", [
    '"https://example.org/AXIsProcessTrusted"',
    r'"diagnostic \"AXIsProcessTrusted\" // /*"',
    '"""\nAXIsProcessTrusted // ignored\n"""',
    '##"AXIsProcessTrusted " // /*"##',
    '/* outer /* nested */ AXIsProcessTrusted " // */',
])
def test_swift_code_preserves_calls_after_literals_and_comments(literal):
    code = swift_code(f'{literal} ; AXIsProcessTrusted() // AXIsProcessTrusted')
    assert code.strip() == "; AXIsProcessTrusted()"


def test_swift_code_keeps_interpolated_calls_and_skips_nested_strings():
    code = swift_code(r'"diagnostic \(format("https://example.org", AXIsProcessTrusted()))"')
    assert "AXIsProcessTrusted()" in code
    assert "example.org" not in code


@pytest.mark.parametrize("filename,forbidden", [
    ("HotkeyMonitor.swift", r"\b(?:CGEvent\s*\.\s*tapCreate\w*|CGEventTapCreate\w*)\b"),
    ("Island.swift", r"\b(?:AXUIElement|AXIsProcessTrusted)\w*"),
    ("CaptureController.swift", r"\bAXIsProcessTrusted(?:WithOptions)?\b"),
])
def test_permission_surface(filename, forbidden):
    source = (Path(__file__).absolute().parents[1] / "Sources" / "Kou" / filename).read_text()
    code = swift_code(source)
    assert not re.search(forbidden, code), f"{filename} uses a restricted permission API"
