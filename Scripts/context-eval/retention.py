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
# After the baseline the base branch replaced Prism Glass with the glass themes: it rewrote
# these agent.md §11 paragraphs and replaced the two Prism Glass records with glass ones.
GLASS_PARAGRAPHS = {(805, 823), (824, 833), (842, 853)}
GLASS_RECORDS = {"docs/decisions/2026-12-04-prism-glass-theme.md": "docs/decisions/2026-12-04-glass-themes.md",
                 "docs/perf/2026-12-04-prism-glass-backdrop.md": "docs/perf/2026-12-04-glass-theme-backdrop.md"}
# Later pull requests on main rewrote these spans, so their baseline text is no longer current:
# #331 restructured CI (agent.md §3 and §15), #330 moved items to the Trash under their own
# names (agent.md §5 and the filesystem contract) and #339 refreshed both READMEs.
MAIN_REWRITES = {("agent.md", (82, 116)): 331, ("agent.md", (1121, 1146)): 331,
                 ("agent.md", (288, 296)): 330,
                 ("docs/workspace-filesystem-contract.md", (600, 619)): 330,
                 ("docs/workspace-filesystem-contract.md", (656, 664)): 330,
                 ("docs/workspace-filesystem-contract.md", (821, 850)): 330,
                 ("README.md", (107, 111)): 339, ("README.zh-Hant.md", (98, 100)): 339}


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
            elif ((source == "agent.md" and (first, last) in GLASS_PARAGRAPHS and b"glacier-glass" in current)
                  or (not current and (ROOT / GLASS_RECORDS.get(source, "missing")).is_file())):
                counts["rewritten for the glass themes"] += 1
            elif (source, (first, last)) in MAIN_REWRITES:
                counts["rewritten by later pull requests on main"] += 1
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
