import csv
import sys
from collections import defaultdict
from itertools import product
from statistics import median

with open(sys.argv[1]) as stream:
    rows = list(csv.DictReader(stream, delimiter="\t"))

arms = ("base", "scan", "candidate")
conditions = list(product(("unicode", "large"), ("inline", "display")))
rounds = [arm for group in ("abc", "cba", "bca", "acb", "cab", "bac") for arm in group]
order = dict(zip("abc", arms))
expected = {
    (str(round_number), order[arm], fixture, command, str(sample))
    for round_number, arm in enumerate(rounds, 1)
    for fixture, command in conditions
    for sample in range(3)
}
columns = ("round", "arm", "file", "command", "sample")
assert len(rows) == len(expected) and {tuple(row[key] for key in columns) for row in rows} == expected

warm = defaultdict(list)
for row in rows:
    if row["sample"] != "0":
        warm[row["file"], row["command"], row["arm"]].append(int(row["elapsed_ns"]))
writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
writer.writerow(("file", "command", "base_ms", "scan_ms", "candidate_ms", "base_to_candidate"))
for fixture, command in conditions:
    times = [median(warm[fixture, command, arm]) / 1e6 for arm in arms]
    writer.writerow((fixture, command, *times, round(times[0] / times[2], 3)))
