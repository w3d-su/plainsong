"""Summarize paired end-to-end costs, separating short and full PDF and subsequent HTML."""
from collections import defaultdict
import csv
import gzip
from hashlib import sha256
import json
from math import ceil, isfinite
from pathlib import Path
from statistics import median
import sys


def require(value, why):
    if not value:
        raise ValueError(why)


def collect(series):
    times = defaultdict(list)
    by_size = {"short": 8, "full": 3}
    labels = ("pdf-keys", "pdf", "html-keys", "html")
    for size, count in by_size.items():
        for n in range(1, count + 1):
            d = series / f"{size}-{n}"
            data = gzip.decompress((d / "samples.txt.gz").read_bytes())
            manifest = json.loads((d / "manifest.json").read_bytes())
            require(sha256(data).hexdigest() == manifest["timingRecordsSHA256"], d)
            order = manifest["order"]
            rows = [line.split() for line in data.decode().splitlines() if " export " in line]
            require(len(rows) == 32 and len(order) == 8, d)
            for i in range(0, 8, 2):
                pair = {}
                for j in (i, i + 1):
                    selected = [x for x in rows if x[:3] == [str(j + 1), order[j], "export"]]
                    require(tuple(x[3] for x in selected) == labels, d)
                    pair[order[j]] = selected
                require(set(pair) == {"main", "pdf"}, d)
                for a, b in zip(pair["main"], pair["pdf"]):
                    task = a[3]
                    for x in (a, b):
                        finish = float(x[8])
                        require(0 < float(x[7]) <= finish and isfinite(finish), d)
                        require(int(x[10]) == (160 if size == "short" and task.startswith("pdf") else 1274), d)
                        require(int(x[11]) > 0, d)
                    times[size, task].append((float(a[8]), float(b[8])))
    return times


def main(root):
    out = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    out.writerow(("pdfSize task launches mainMedianMs candidateMedianMs mainP95Ms candidateP95Ms "
                  "medianDifferenceMs medianPairedChangeMs slowerPairs").split())
    for group, pairs in collect(root).items():
        a, b = zip(*pairs)
        deltas = [y - x for x, y in pairs]
        slot = ceil(.95 * len(pairs)) - 1
        values = [median(a), median(b), sorted(a)[slot], sorted(b)[slot], median(b) - median(a), median(deltas)]
        out.writerow([*group, len(pairs), *(f"{x:.3f}" for x in values), sum(d > 0 for d in deltas)])


if __name__ == "__main__":
    main(Path(sys.argv[1]))
