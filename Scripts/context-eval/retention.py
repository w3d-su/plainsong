"""Account for the original enforceable and judgment claims against the current documentation."""

from collections import Counter, defaultdict
import csv
import gzip
import json
from pathlib import Path
import re
import tempfile

from trial import REG, ROOT, git, unpack_inputs


REPORT = REG.parent
REFERENCE = "project-reference.md"
ENTRY_POINTS = {"README.md": (68, 70), "README.zh-Hant.md": (65, 67)}


def comparable(text):
    text = re.sub(r"\[(?:release performance gates|發布效能預算)\]\((?:\.\./)*release-performance\.md\)",
                  "agent.md §12", text, flags=re.I)
    text = re.sub(r"(?:14e1b24a:)?(?:project-reference|agent)\.md", "agent.md", text, flags=re.I)
    return text.replace("`agent.md`", "agent.md")


def verify(store):
    with (REPORT / "files.tsv").open() as stream:
        blobs = {row["path"]: row["baseline_blob"] for row in csv.DictReader(stream, delimiter="\t")}
    claims = defaultdict(list)
    with gzip.open(REPORT / "claims.jsonl.gz", "rt") as stream:
        for line in stream:
            claim = json.loads(line)
            if claim["class"] in {"M", "J"}:
                claims[claim["file"]].append(claim)
    counts, missing = Counter(), []
    for source, rows in claims.items():
        path = ROOT / (REFERENCE if source == "agent.md" else source)
        current = path.read_bytes() if path.is_file() else b""
        baseline = git(store, "cat-file", "blob", blobs[source])
        if current == baseline:
            counts["retained"] += len(rows)
            continue
        old = baseline.decode().splitlines()
        searchable = comparable(current.decode())
        for row in rows:
            first, last = row["lines"]
            span = comparable("\n".join(old[first - 1:last]))
            if span in searchable:
                counts["relocated" if source == "agent.md" else "retained"] += 1
            elif ENTRY_POINTS.get(source) == (first, last) and f"]({REFERENCE})".encode() in current:
                counts["superseded mandatory full-root read"] += 1
            else:
                missing.append((source, row["lines"], row["class"]))
    return dict(sorted(counts.items())), missing


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temporary:
        store = Path(temporary)
        unpack_inputs(store)
        totals, gaps = verify(store)
    print(json.dumps({"counts": totals, "unaccounted": gaps}, indent=2))
    raise SystemExit(bool(gaps))
