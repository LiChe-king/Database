"""按物理行统计项目自有源码，排除空行、注释、文档字符串、第三方代码及测试。"""
from pathlib import Path
import ast
import io
import re
import tokenize

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ("db/*.sql", "app/*.py", "app/templates/*.html", "app/static/station.css", "app/static/station.js")


def python_lines(source):
    lines = set()
    docstrings = set()
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            if ast.get_docstring(node) is not None:
                doc = node.body[0]
                docstrings.update(range(doc.lineno, doc.end_lineno + 1))
    for token in tokenize.generate_tokens(io.StringIO(source).readline):
        if token.type in (tokenize.COMMENT, tokenize.ENDMARKER):
            continue
        for offset, part in enumerate(token.string.splitlines()):
            if part.strip():
                lines.add(token.start[0] + offset)
    return len(lines - docstrings)


def count(path):
    source = path.read_text(encoding="utf-8-sig")
    if path.suffix == ".py":
        return python_lines(source)
    if path.suffix == ".sql":
        source = re.sub(r"'(?:''|[^'])*'|--[^\n]*|/\*.*?\*/",
                        lambda m: m[0] if m[0].startswith("'") else "\n" * m[0].count("\n"),
                        source, flags=re.S)
    else:
        source = re.sub(r"/\*.*?\*/|<!--.*?-->|\{#.*?#\}", "", source, flags=re.S)
    return sum(bool(line.strip()) for line in source.splitlines())


if __name__ == "__main__":
    total = 0
    for pattern in SOURCES:
        subtotal = sum(count(path) for path in ROOT.glob(pattern))
        print(f"{pattern:24} {subtotal:5d}")
        total += subtotal
    print(f"{'Total':24} {total:5d}")
