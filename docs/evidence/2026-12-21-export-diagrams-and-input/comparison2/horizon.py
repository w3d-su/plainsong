"""Compare short PDF input at identical wall-clock deadlines including after either export ends."""

from collections import defaultdict
import csv
from pathlib import Path
import runpy
from statistics import median
import sys
import tempfile

from report import COMPARE, ORDER, PAIRED, quantiles, require


def describe(name, action, values, writer):
    total = [[event[k]["total"] for event in values] for k in ("main", "fix")]
    paired = [b - a for a, b in zip(*total)]
    writer.writerow([name, action, len(values),
                     *(x for group in total for x in quantiles(group)),
                     *(sum(x >= 16 for x in group) for group in total),
                     f"{median(paired):.3f}", sum(x > 0 for x in paired)])


def main():
    base = Path(__file__).resolve().parent
    compare, paired = (runpy.run_path(str(path)) for path in (COMPARE, PAIRED))
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow("scope key perArm mainP50 mainP95 fixP50 fixP95 mainAtLeast16 fixAtLeast16 "
                    "medianPairedDelta higherInputs".split())
    groups = defaultdict(list)
    with tempfile.TemporaryDirectory() as temp:
        _, replay = compare["load_harness"](Path(temp))
        for series in ORDER:
            if not series.startswith("short-"):
                continue
            _, launches = paired["read"](base / series, compare, replay)
            for i in range(0, len(launches), 2):
                rows = dict(launches[i:i + 2])
                require(set(rows) == {"main", "pdf"}, "Missing pair")
                finish = {arm: record[3]["pdf-keys"]["finish"] for arm, record in rows.items()}
                events = [[k for k in rows[arm][2] if k["label"] == "pdf"] for arm in ("main", "pdf")]
                require(min(map(len, events)) >= 32, "Missing scheduled inputs")
                for n in range(32):
                    a, b = [values[n] for values in events]
                    due = 40 + 80 * n
                    require(a["action"] == b["action"] and a["deadline"] == b["deadline"] == due,
                            "Mismatched event")
                    active = {arm for arm, end in finish.items() if due < end}
                    point = dict(main=a, fix=b)
                    labels = ["first32", f"due-{due}"]
                    if n >= 2:
                        labels.append("sustained30")
                        labels.append("both" if len(active) == 2 else "mainOnly" if "main" in active
                                      else "fixOnly" if "pdf" in active else "neither")
                    for label in labels:
                        groups[label, "both"].append(point)
                        if not label.startswith("due-"):
                            groups[label, a["action"]].append(point)
    require(len(groups["first32", "both"]) == 1024 and len(groups["sustained30", "both"]) == 960,
            "Incomplete short PDF launches")
    for (scope, action), values in groups.items():
        describe(scope, action, values, writer)


if __name__ == "__main__":
    main()
