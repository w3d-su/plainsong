"""Index baseline blobs and classify prose spans without duplicating the instructions in Git."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from collections import Counter
import csv
import gzip
import json
from pathlib import Path
import re
import subprocess
import tempfile

from trial import ROOT, SPEC, chat, parse, unpack_inputs, write_json


REPORT = ROOT / "docs/evaluations/agent-context"
BASE = SPEC["baseline"]
TEXT = {".md", ".mdx", ".mdc", ".rst", ".adoc", ".txt", ".markdown"}
CLASSES = {"R": "restates code/types", "M": "mechanically enforceable",
           "J": "irreducible judgment", "E": "evidence, example or non-instruction"}
DATA_ROLES = {"fixture", "legal", "artifact", "tool input", "executable rule"}
CLASSIFIER = """Classify numbered source spans in a repository instruction audit.
R: description of an existing implementation, interface, literal, test or source layout recoverable from code.
M: prescriptive, objectively testable behavior or process that a type, test, lint, or CI gate could enforce.
J: real product judgment, owner approval, human acceptance, rationale or design tradeoff.
E: non-instructional historical observation/measurement, heading, example, metadata, user documentation, legal or fixture text.
Give priority to M over R when a span explicitly requires future behavior. Do not treat past measurements as requirements.
Classify each individual numbered item in order. Return JSON {"groups":{"R":[...],"M":[...],"J":[...],"E":[...]}}.
Use strings like "2-15" to abbreviate runs of consecutive item numbers. Every number must occur exactly once."""


def executable_rule(name):
    return (name in {".swiftformat", ".swiftlint.yml", ".gitignore", "Makefile", "project.yml", "preview-src/package.json"}
            or name.startswith((".github/workflows/", "Scripts/check-", "Scripts/ci/check-"))
            or name.endswith("/Package.swift"))


def role(name):
    path = Path(name)
    if executable_rule(name):
        return "executable rule"
    if path.name.startswith(("LICENSE", "COPYING", "NOTICE")) or "/third-party/" in name:
        return "legal"
    if "Fixtures" in path.parts or "IOSAcceptanceTests/Resources" in name:
        return "fixture"
    if path.name.lower() in {"agent.md", "agents.md", "claude.md", ".cursorrules", "skill.md"}:
        return "instruction"
    if path.suffix.lower() not in TEXT:
        return "artifact"
    if name.startswith("Scripts/"):
        return "tool input"
    if name.startswith("README") or name.endswith("VENDORED.md"):
        return "reader documentation"
    if "handoffs" in path.parts or path.name in {"launch-prompts.md", "codex-handoff.md"}:
        return "agent handoff"
    if "evidence" in path.parts or "perf" in path.parts or path.name == "perf-log.md":
        return "evidence"
    if "decisions" in path.parts or path.name == "decision-log.md":
        return "decision record"
    return "specification"


def spans(text):
    paragraph = []
    fenced = None
    for index, line in enumerate([*text.splitlines(), ""], 1):
        fence = re.match(r"^\s*(`{3,}|~{3,})", line)
        if fenced:
            if fence and fence[1].startswith(fenced):
                yield start, index, "(code or command example)", True
                fenced = None
            continue
        if not line.strip() or fence or re.match(r"^\s*([-*+]\s|\d+[.)]\s|[#|>])", line):
            if paragraph:
                yield from clauses(paragraph)
                paragraph = []
        if fence:
            fenced, start = fence[1], index
        elif line.strip() and not re.fullmatch(r"[\s|:=-]+", line):
            paragraph.append((index, line.strip()))
    if fenced:
        yield start, index - 1, "(code or command example)", True


def clauses(paragraph):
    source = " ".join(text for _, text in paragraph)
    for part in re.split(r"(?<=[.!?])\s+(?=[A-Z`*])|(?<=[。！？；])|;\s+(?=[a-zA-Z])", source):
        if part.strip():
            yield paragraph[0][0], paragraph[-1][0], part.strip(), source.startswith("#")


def fenced_claims(text):
    for match in re.finditer(r"(?ms)^(`{3,}|~{3,})([^\n`]*)\n(.*?)^\1[ \t]*$", text):
        language = match[2].strip().lower()
        first = text.count("\n", 0, match.start(3)) + 1
        body = match[3]
        if language in {"text", "markdown", "md", ""}:
            for start, end, phrase, heading in spans(body):
                yield first + start - 1, first + end - 1, phrase, "E" if heading else None
        elif language in {"swift", "typescript", "ts"}:
            for offset, line in enumerate(body.splitlines()):
                if re.search(r"\b(?:func|class|struct|protocol|enum|let|var|interface|typealias)\b", line):
                    yield first + offset, first + offset, line.strip(), "R"


def enumerate_inputs(store):
    records = subprocess.check_output(["git", "-C", store, "ls-tree", "-rlz", BASE])
    files, claims = [], []
    for entry in records.rstrip(b"\0").split(b"\0"):
        header, raw = entry.split(b"\t", 1)
        path = raw.decode()
        leaf = Path(path)
        if not (executable_rule(path) or path.startswith("docs/") or leaf.suffix.lower() in TEXT or
                leaf.name.startswith(("LICENSE", "COPYING", "NOTICE")) or leaf.name == ".cursorrules"
                or any(folder in leaf.parts for folder in ("skills", ".cursor"))):
            continue
        _, _, blob, size = header.split()
        kind = role(path)
        files.append([path, int(size), kind, blob.decode()])
        if kind in DATA_ROLES:
            continue
        data = subprocess.check_output(["git", "-C", store, "cat-file", "blob", blob])
        for first, last, text, decorative in spans(data.decode()):
            claims.append({"file": path, "lines": [first, last], "text": text,
                           "class": "E" if decorative else None})
    for path, _, kind, blob in files:
        if kind in DATA_ROLES:
            continue
        text = subprocess.check_output(["git", "-C", store, "cat-file", "blob", blob]).decode()
        for first, last, phrase, label in fenced_claims(text):
            claims.append({"file": path, "lines": [first, last], "text": phrase, "class": label})
    return files, claims


def classify(job, cache):
    import hashlib
    indices, texts = zip(*job)
    key = hashlib.sha256(json.dumps(job, ensure_ascii=False).encode()).hexdigest()
    save = cache / (key + ".json")
    if save.exists():
        return json.loads(save.read_bytes())
    content = "\n".join(f"{n + 1} {text}" for n, text in enumerate(texts))
    messages = [{"role": "system", "content": CLASSIFIER}, {"role": "user", "content": content}]
    for attempt in range(3):
        response = chat(SPEC["worker"], messages)
        answer = response["choices"][0]["message"]["content"]
        try:
            groups = parse(answer)["groups"]
            result = {}
            for label, numbers in groups.items():
                assert label in CLASSES
                for number in numbers:
                    ends = [int(value) for value in str(number).split("-")]
                    for value in range(ends[0], ends[-1] + 1):
                        assert 1 <= value <= len(texts) and indices[value - 1] not in result
                        result[indices[value - 1]] = label
            assert len(result) == len(texts)
            write_json(save, result)
            return result
        except (ValueError, AssertionError, KeyError, TypeError):
            if attempt == 2:
                if len(job) == 1:
                    raise
                split = len(job) // 2
                return {**classify(job[:split], cache), **classify(job[split:], cache)}
            messages.extend([{"role": "assistant", "content": answer},
                             {"role": "user", "content": f"Correct the groups: assign every item from 1 through {len(texts)} exactly once."}])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("cache", type=Path)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    args.cache.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory() as temporary:
        store = Path(temporary)
        unpack_inputs(store)
        files, claims = enumerate_inputs(store)
    with (REPORT / "files.tsv").open("w") as stream:
        writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
        writer.writerows([["path", "bytes", "role", "baseline_blob"], *files])
    jobs, group, size = [], [], 0
    for index, row in enumerate(claims):
        if row["class"]:
            continue
        text = row["text"]
        if group and (size + len(text) > 21000 or len(group) == 110):
            jobs.append(group)
            group, size = [], 0
        group.append((index, text))
        size += len(text)
    if group:
        jobs.append(group)
    print(len(files), "files", len(claims), "spans", len(jobs), "classification batches", flush=True)
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = [pool.submit(classify, job, args.cache) for job in jobs]
        for ordinal, future in enumerate(as_completed(futures), 1):
            for index, label in future.result().items():
                claims[int(index)]["class"] = label
            if ordinal % 20 == 0:
                print(ordinal, "batches classified", flush=True)
    assert all(row["class"] in CLASSES for row in claims)
    with (REPORT / "claims.jsonl.gz").open("wb") as raw:
        with gzip.GzipFile(fileobj=raw, mode="wb", mtime=0) as stream:
            for row in claims:
                stream.write((json.dumps(row, ensure_ascii=False) + "\n").encode())
    print(dict(Counter(row["class"] for row in claims)), flush=True)


if __name__ == "__main__":
    main()
