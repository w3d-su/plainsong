"""Check teardown impact on both the edited operation and its follow-up without typing."""
from collections import defaultdict
import csv
from pathlib import Path
from statistics import median
import sys

from report import p95, require


def main():
    folder = Path(__file__).resolve().parent
    rows = defaultdict(list)
    with (folder / "shutdown.tsv").open() as f:
        for r in csv.DictReader(f, delimiter="\t"):
            mode = r["id"].split("-")[1].split("_")[0]
            typing = "typing" if r["product"].endswith("-keys") else "no-input"
            require((int(r["activeInputs"]) > 0) == (typing == "typing"), "Missing active inputs")
            rows[mode, typing].append(r)
    require(len(rows) == 8, "Wrong number of comparisons")
    out = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    out.writerow("mode operation exports drainMedian notificationMedian teardownMedian teardownP95 "
                 "teardownAtLeast16 afterExitMedian blockedReturns overlappingReturns".split())
    for (mode, label), group in rows.items():
        require(len(group) == 16, "Incomplete observations")

        def values(key):
            return [float(item[key]) for item in group]

        def mid(key):
            return f"{median(values(key)):.3f}"

        delays = values("teardownDelayMs")
        out.writerow([mode, label, len(group), mid("drainMs"), mid("notifyMs"), mid("teardownDelayMs"),
                      f"{p95(delays):.3f}", sum(n >= 16 for n in delays), mid("afterExitDelayMs"),
                      int(sum(values("blockedReturns"))), int(sum(values("overlappingReturns")))])


if __name__ == "__main__":
    main()
