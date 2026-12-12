import csv
import sys
from collections import defaultdict
from statistics import median

samples = defaultdict(list)
with open(sys.argv[1]) as stream:
    rows = list(csv.DictReader(stream, delimiter="\t"))
assert len(rows) == 864
assert len({(r["round"], r["fixture"], r["repetitions"], r["sample"]) for r in rows}) == len(rows)
for row in rows:
    if int(row["sample"]) > 0:
        samples[row["fixture"], int(row["repetitions"]), row["arm"]].append(int(row["elapsed_ns"]))
assert len(samples) == 72 and all(len(times) == 8 for times in samples.values())
writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
writer.writerow(["fixture", "repetitions", "base_median_ms", "candidate_median_ms", "median_speedup"])
for fixture, size in sorted({(fixture, size) for fixture, size, _ in samples}):
    base = median(samples[fixture, size, "base"])
    candidate = median(samples[fixture, size, "final"])
    writer.writerow([fixture, size, base / 1e6, candidate / 1e6, round(base / candidate, 3)])
