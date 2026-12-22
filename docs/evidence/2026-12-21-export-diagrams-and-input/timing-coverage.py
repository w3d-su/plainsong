"""Count missing optional render timings, retaining complete end-to-end samples."""

from collections import defaultdict
import csv
import gzip
from hashlib import sha256
import json
from pathlib import Path
from statistics import median
import sys


def require(value, message):
    if not value:
        raise ValueError(message)


def groups(folder):
    for series in sorted(folder.glob("comparison*")):
        if not series.is_dir():
            continue
        cases = defaultdict(list)
        n = 0
        for p in sorted(series.glob("*/samples.txt.gz")):
            if not p.parent.name.startswith(("short-", "full-")):
                continue
            data = gzip.decompress(p.read_bytes())
            manifest = json.loads((p.parent / "manifest.json").read_bytes())
            require(sha256(data).hexdigest() == manifest["timingRecordsSHA256"], p)
            rows = data.decode().splitlines()
            require(rows.pop(0) == "PDF1 " + p.parent.name.split("-")[0], p)
            for index, arm in enumerate(manifest["order"], 1):
                jobs = [v.split() for v in rows if v.startswith(f"{index} {arm} export ")]
                require(len(jobs) == 4 and {v[3] for v in jobs} == {"html", "html-keys", "pdf", "pdf-keys"}, p)
                for v in jobs:
                    inspected, begin, end, ready, finish = map(float, v[4:9])
                    require(0 <= inspected <= begin < end <= ready <= finish and int(v[11]) > 0, (p, v))
                    cases[arm, v[3].split("-")[0]].append(((end - begin) / 1000, finish / 1000))
                    n += 1
        require(n == 352, (series, n))
        for (arm, format_name), results in sorted(cases.items()):
            yield series.name, arm, "cold", format_name, results
    runtime = folder / "runtime"
    for source in sorted(runtime.glob("*/*.json")):
        if source.name not in {"diagrams.json", "translated.json"}:
            continue
        test = json.loads(source.read_bytes())
        if source.name == "translated.json":
            test = test["diagrams"]
        cases = defaultdict(list)
        for job in test["runs"]:
            require(job["completedVersion"] == 11 and job["bytes"] > 0, source)
            value = job.get("renderSeconds")
            require(value is None or 0 < value < 15, source)
            require(job["elapsedSeconds"] > 0, source)
            cases[job["diagrams"], job["product"]].append((value, job["elapsedSeconds"]))
        for (count, format_name), results in sorted(cases.items()):
            yield source.parent.name, ("x86_64" if source.name == "translated.json" else "arm64"), count, format_name, results


def main(base):
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow("series arm diagrams product exports timingSamples missingTiming totalMinS totalMedianS totalMaxS".split())
    for batch, arm, size, product, entries in groups(base):
        totals = [seconds for _, seconds in entries]
        measured = sum(t is not None for t, _ in entries)
        writer.writerow([batch, arm, size, product, len(entries), measured, len(entries) - measured,
                         *(f"{v:.3f}" for v in (min(totals), median(totals), max(totals)))])


if __name__ == "__main__":
    main(Path(__file__).resolve().parent)
