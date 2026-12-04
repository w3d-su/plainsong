"""Publish per-file disposition, prompt costs and the evidence needed to replay grading."""

from collections import Counter, defaultdict
import csv
import difflib
import gzip
import hashlib
import json
from pathlib import Path
import re
import statistics
import sys
import tarfile

from trial import REG, ROOT, SPEC, catalogue, git, write_json
from inventory import DATA_ROLES


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_index():
    locations = defaultdict(set)
    pattern = re.compile(r"\b(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z_]\w*)|\bfunc\s+(test[A-Z]\w*)\s*\(")
    for raw in git(ROOT, "ls-tree", "-rz", "--name-only", SPEC["baseline"]).decode().strip("\0").split("\0"):
        if not raw.endswith(".swift") or raw.startswith(("docs/", "Fixtures/")):
            continue
        source = ROOT / raw
        if not source.is_file():
            continue
        text = source.read_text()
        for lineno, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith(("//", "*")):
                continue
            for declaration in pattern.finditer(line):
                symbol = declaration[1] or declaration[2]
                locations[symbol].add(f"{raw}:{lineno}")
    return locations


def main(out):
    report = REG.parent
    scores = json.loads((report / "scorecard.json").read_bytes())
    available = {}
    opened = Counter()
    costs = defaultdict(list)
    manifest = {}
    bundle = report / "replicates.tar.gz"
    with tarfile.open(bundle, "w:gz") as archive:
        for run in scores["runs"]:
            folder = out / run["id"]
            arm = run["arm"]
            if arm not in available:
                available[arm] = catalogue(folder / "repo", arm)
            opened.update(set(run["opened"]))
            wire = json.loads((folder / "wire.json").read_bytes())
            costs[arm].append(wire[0]["response"]["usage"]["prompt_tokens"])
            for name in ("wire.json", "worker.json", "audit.json", "packet.json",
                         "judge-wire.json", "judge.json", "probes.json", "compiler.log", "probe"):
                file = folder / name
                if file.exists():
                    target = f"{run['id']}/{name}"
                    archive.add(file, arcname=target)
                    manifest[target] = digest(file)
        for name in ("allocation.json", "registration.json", "baseline/probe"):
            archive.add(out / name, arcname=name)
            manifest[name] = digest(out / name)
        driver = out / scores["runs"][0]["id"] / "build-input/main.swift"
        archive.add(driver, arcname="driver-as-tested.swift")
        manifest["driver-as-tested.swift"] = digest(driver)
    write_json(report / "receipt-hashes.json", manifest)
    with (report / "files.tsv").open() as stream:
        files = list(csv.DictReader(stream, delimiter="\t"))
    removed_lines = {}
    current_sizes = {}
    for file in files:
        path = file["path"]
        local = ROOT / path
        current_sizes[path] = local.stat().st_size if local.is_file() else 0
        if file["role"] in DATA_ROLES:
            continue
        if not local.exists() or local.is_symlink():
            removed_lines[path] = None
        else:
            baseline = git(ROOT, "cat-file", "blob", file["baseline_blob"])
            current = local.read_bytes()
            if baseline != current:
                old = baseline.decode().splitlines()
                kept = set()
                for start, _, length in difflib.SequenceMatcher(None, old, current.decode().splitlines(), autojunk=False).get_matching_blocks():
                    kept.update(range(start + 1, start + length + 1))
                removed_lines[path] = set(range(1, len(old) + 1)) - kept
    counts = defaultdict(Counter)
    decisions = Counter()
    symbols = source_index()
    with gzip.open(report / "claims.jsonl.gz", "rt") as source, \
            gzip.open(report / "claim-disposition.jsonl.gz", "wt") as ledger:
        for line in source:
            row = json.loads(line)
            path, label = row["file"], row["class"]
            counts[path][label] += 1
            first, last = row["lines"]
            removed = removed_lines.get(path, set())
            if removed is None or all(position in removed for position in range(first, last + 1)):
                action = "removed"
            elif any(position in removed for position in range(first, last + 1)):
                action = "partly edited"
            else:
                action = "retained"
            decisions[label, action] += 1
            if label in {"R", "M", "J"}:
                identifiers = set(re.findall(r"\b[a-zA-Z_]\w*\b", row["text"]))
                refs = sorted({next(iter(symbols[name])) for name in identifiers
                               if name in symbols and len(symbols[name]) == 1})
                ledger.write(json.dumps({"file": path, "lines": row["lines"], "text": row["text"],
                                         "class": label, "disposition": action, "named_declarations": refs},
                                        ensure_ascii=False) + "\n")
    with (report / "disposition.tsv").open("w") as stream:
        writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
        writer.writerow(["path", "baseline_bytes", "current_bytes", "role", "available_arms",
                         "worker_open_count", "R", "M", "J", "E"])
        for file in files:
            path = file["path"]
            writer.writerow([path, file["bytes"], current_sizes[path], file["role"],
                             "".join(arm for arm in "ABC" if path in available[arm]), opened[path],
                             *(counts[path][label] for label in "RMJE")])
    write_json(report / "totals.json", {
        "baseline": SPEC["baseline"], "registration_sha256": digest(REG), "receipts_sha256": digest(bundle),
        "files": len(files), "roles": Counter(file["role"] for file in files),
        "baseline_bytes": sum(int(file["bytes"]) for file in files),
        "first_request_prompt_tokens": {arm: statistics.median(values) for arm, values in costs.items()},
        "claims": {label: {action: count for (category, action), count in decisions.items() if category == label}
                   for label in "RMJE"}})


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
