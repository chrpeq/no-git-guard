#!/usr/bin/env python3
"""JSONC (JSON with comments) reader.

Editor and agent settings files (VS Code ``settings.json``, Claude Code
``settings.json``, Gemini/Antigravity ``settings.json``) accept ``//`` and
``/* */`` comments and trailing commas, which ``json.loads`` rejects. This
module strips both, outside string literals only, and hands the result to the
standard JSON parser, so every value keeps its JSON meaning.

Self-contained on purpose: copy the file into another project unchanged.

Command line: ``python3 jsonc.py FILE`` prints the file as compact JSON on
stdout (exit 0) or a one-line reason on stderr (exit 1).
"""
from __future__ import annotations

import json
import sys
from typing import Any

__all__ = ["JsoncError", "strip", "loads", "load_path"]


class JsoncError(ValueError):
    """The text is not valid JSONC."""


def _strip_comments(text: str) -> str:
    out: list[str] = []
    i, n, in_string = 0, len(text), False
    while i < n:
        c = text[i]
        if in_string:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if c == '"':
                in_string = False
            i += 1
            continue
        if c == '"':
            in_string = True
            out.append(c)
            i += 1
            continue
        if c == "/" and text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c == "/" and text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end < 0:
                raise JsoncError(f"unterminated block comment at offset {i}")
            # Keep a separator so `1/* */2` cannot fuse into `12`.
            out.append(" ")
            i = end + 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def _strip_trailing_commas(text: str) -> str:
    out: list[str] = []
    i, n, in_string = 0, len(text), False
    while i < n:
        c = text[i]
        if in_string:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if c == '"':
                in_string = False
            i += 1
            continue
        if c == '"':
            in_string = True
        elif c == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        out.append(c)
        i += 1
    return "".join(out)


def strip(text: str) -> str:
    """Return ``text`` as plain JSON: comments and trailing commas removed.

    Comments go first, so a comment between a comma and a closing bracket
    cannot hide that comma from the second pass.
    """
    return _strip_trailing_commas(_strip_comments(text))


def loads(text: str) -> Any:
    """Parse JSONC text; raise :class:`JsoncError` with the parser's reason."""
    try:
        return json.loads(strip(text))
    except json.JSONDecodeError as exc:
        raise JsoncError(f"invalid JSON after comment removal: {exc.msg} at line {exc.lineno} column {exc.colno}") from exc


def load_path(path: str) -> Any:
    """Read and parse a JSONC file (UTF-8, optional byte-order mark)."""
    try:
        with open(path, encoding="utf-8-sig") as handle:
            return loads(handle.read())
    except OSError as exc:
        raise JsoncError(f"cannot read {path}: {exc.strerror}") from exc
    except UnicodeDecodeError as exc:
        raise JsoncError(f"{path} is not UTF-8: {exc.reason}") from exc


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: jsonc.py FILE", file=sys.stderr)
        return 2
    try:
        value = load_path(argv[1])
    except JsoncError as exc:
        print(f"jsonc: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(value, separators=(",", ":"), ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
