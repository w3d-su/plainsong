import base64
import itertools
from collections import Counter
from pathlib import Path
import re
import sys


def utf16_length(text):
    return len(text.encode("utf-16-le")) // 2


def row_cells(text):
    pipes = []
    escapes = 0
    for index, char in enumerate(text):
        if char == "|" and escapes % 2 == 0:
            pipes.append(index)
        escapes = escapes + 1 if char == "\\" else 0
    if not pipes:
        return []
    content = [text[start + 1:end] for start, end in zip([-1, *pipes], [*pipes, len(text)])]
    if not content[-1].strip(" \t"):
        content.pop()
    if content and not content[0].strip(" \t"):
        content.pop(0)
    return content


def documents():
    headers = ["| α | 🧪 |", "表|書", "|a||", "just a paragraph", "|", r"x\|y"]
    delimiters = ["|---|:--|", "---|---", "|---|", "|-|-|", "||", "| -- | x |"]
    bodies = [["|茶|x|", "|---|---|", "| |後|"], [r"|a\|b|c|", "|  |", r"\|文"],
              ["paragraph", "a|b", "--|--", "x|y"], ["|  |  |", "wide|body|row", "|a|"]]
    endings = ["\n", "\r", "\r\n", "\u2028", "\u2029"]
    for doc, (head, sep, body, index) in enumerate(itertools.product(headers, delimiters, bodies, range(5))):
        source = "p|reamble" + "".join(endings[(index + offset) % 5] + line
                                        for offset, line in enumerate([head, sep, *body], 1))
        if doc % 2 == 0:
            source += endings[index]
        offset, rows = 0, []
        for match in re.finditer(r"([^\r\n]*)(\r\n|\r|\n|$)", source):
            line, ending = match.groups()
            end = offset + utf16_length(line)
            cells = row_cells(line)
            delimiter = bool(cells) and all(re.fullmatch(r":?-+:?", cell.strip(" \t")) for cell in cells)
            rows.append((offset, end, len(cells), delimiter, ending))
            offset = end + len(ending)
        yield source, rows


def table_at(rows, caret):
    current = next((ix for ix, (start, end, *_) in enumerate(rows) if start <= caret <= end), None)
    if current is None or not rows[current][2]:
        return None
    first = current
    while first > 0 and rows[first - 1][2]:
        first -= 1
    for index in range(first + 1, len(rows)):
        prev, row = rows[index - 1:index + 1]
        if not row[2]:
            break
        if row[3] and prev[2] == row[2]:
            return (prev, row) if index - 1 <= current else None
    return None


fixtures = list(documents())
counts = Counter()
samples = {}
baseline, candidate = map(Path, sys.argv[1:])
with baseline.open() as old, candidate.open() as new:
    for before, after in itertools.zip_longest(old, new):
        assert before is not None and after is not None
        first, second = (line.rstrip("\n").split("\t") for line in (before, after))
        assert first[:3] == second[:3]
        doc, caret, command = map(int, first[:3])
        if before == after:
            counts["identical"] += 1
            continue
        source, rows = fixtures[doc]
        table = table_at(rows, caret)
        if len(second) == 3 and table is None:
            counts["no valid table at caret"] += 1
            continue
        if command == 2 and table and len(first) == len(second) == 8:
            head, separator = table
            replacement = base64.b64decode(second[5]).decode()
            if (caret == head[1] and int(second[3]) == separator[1] and second[4] == "0"
                    and replacement == separator[4] + base64.b64decode(first[5]).decode().lstrip("\r\n")
                    and int(second[6]) == separator[1] + len(separator[4]) + 2 and second[7] == "1"):
                counts["insert after header delimiter"] += 1
                continue
        counts["unexplained"] += 1
        samples.setdefault(command, (source, first, second, table))
print("documents", len(fixtures), "comparisons", sum(counts.values()), dict(counts))
for sample in samples.values():
    print(repr(sample))
assert not samples
