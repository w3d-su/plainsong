"""Recompute the crossed experiment directly from the Release trace records."""

import csv
import gzip
from hashlib import sha256
import json
from pathlib import Path
from statistics import mean
import sys


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def analyze(name, number, row):
    initial, _ = row["js"][0]
    require(initial[0] == "script" and initial[2:] == [row["count"], "hidden"], "Wrong input or visible view")
    records = [r for block, _ in row["js"] if isinstance(block[0], list) for r in block]
    require([x[0] for x in records] == list(range(1, len(records) + 1)), "Missing batch")
    require(all(x[4] == 19 for x in records), "Different geometry workload")
    require(row["meter"] and row["chunk"] > row["count"], "Wrong measurement parameters")
    seconds = row["timings"]["render"]
    reply = row["reply"]
    if "ready" in reply:
        ready = reply["ready"]
        require(ready["bytes"] > 0 and ready["omissions"] == 0 and ready["version"] == 11, "Bad reply")
        require(len(records) == row["count"] == row.get("svgCount", row.get("orderedResultLabels")), "Lost results")
        require("barrier" in row["timings"], "Missing export barrier")
        require((row["product"] == "pdf") == ("capture" in row["timings"]), "Incorrect stages")
        status = "ready"
    else:
        require(reply == {"renderFailed": {"_0": "timeout"}} and seconds >= 15, "Different failure")
        require(set(row["timings"]) == {"render"} and "artifactSHA256" not in row, "Wrong timeout stage")
        status = "timeout"
    # A 0 ms maximum has no unique slowest read. Older exploratory traces omit its index.
    peak = [x for x in records if len(x) == 9 and x[6] > 0]
    first_bound = sum(x[7] == 1 and x[8] == "getBoundingClientRect" for x in peak)
    result = [name, number, row["count"], row["product"], row["theme"], int(row.get("awaited", False)),
              row["mode"], status, seconds, len(records)]
    for group in [records[:32], records[-32:]]:
        result.extend(f"{mean(x[col] for x in group):.2f}" for col in (2, 5))
    return result + [first_bound, len(peak)]


def main():
    here = Path(__file__).resolve().parent
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow(["series", "index", "count", "format", "theme", "await", "publication", "status",
                     "initialSeconds", "recorded", "first32Ms", "first32ReadsMs", "last32Ms", "last32ReadsMs",
                     "firstBoundsLargest", "timedPeaks"])
    for name, count in (("first", 5), ("crossed", 16), ("second", 10)):
        report = json.loads(gzip.decompress((here / f"{name}.json.gz").read_bytes()))
        script = (here / ("meter-first.js" if name == "first" else "meter.js")).read_bytes()
        require(sha256(script).hexdigest() == report["probe"], "Changed meter")
        require(len(report["runs"]) == count, "Incomplete series")
        for i, row in enumerate(report["runs"], 1):
            writer.writerow(analyze(name, i, row))


if __name__ == "__main__":
    main()
