"""Paired short-PDF checks independent of the E9 and physical typing gates.

With --check, exit 1 for observed increases or unobserved coverage. Without
it, only verify and print evidence. No hosted result certifies physical input.
"""

import argparse
import csv
from math import ceil, isfinite
from pathlib import Path
import runpy
from statistics import median
import sys

schedule = runpy.run_path(str(Path(__file__).with_name("schedule.py")))
require = schedule["require"]
HEADERS = ("window action pairs mainN candidateN mainMedian candidateMedian mainP95 candidateP95 "
           "mainLate candidateLate pairedLaunchMedian slowerLaunches fasterLaunches "
           "deltaSum waitSum handlerCPUSum otherCPUSum offCPUSum observedIncreases").split()


def metrics(keys):
    values = sorted(k["total"] for k in keys)
    require(values and all(isfinite(x) and x >= 0 for x in values), "Missing or invalid durations")
    return median(values), values[ceil(.95 * len(values)) - 1], sum(x >= 16 for x in values)


def pieces(keys):
    # Additive wall time on the host. This is not a WindowServer or GPU trace.
    return [sum(k["total"] for k in keys), sum(k["wait"] for k in keys),
            sum(k["handlerCPU"] for k in keys), sum(k["cpu"] - k["handlerCPU"] for k in keys),
            sum(k["display"] - k["cpu"] for k in keys)]


def signalled(x, y, change, n, m):
    return [name for name, changed in (
        ("median", y[0] > x[0]), ("p95", y[1] > x[1]), ("late-count", y[2] > x[2]),
        ("late-share", n * y[2] > m * x[2]), ("paired-median", change > 0)
    ) if changed]


def compare(label, action, groups):
    selected = [[[k for k in keys if action == "all" or k["action"] == action]
                 for keys in pair] for pair in groups]
    a, b = [[k for p in selected for k in p[arm]] for arm in (0, 1)]
    require(a and b, f"No data in {label} {action}")
    paired = [metrics(y)[0] - metrics(x)[0] for x, y in selected if x and y]
    require(paired, "No complete launch pair")
    x, y = metrics(a), metrics(b)
    change = median(paired)
    flags = signalled(x, y, change, len(a), len(b))
    if len(paired) != len(selected):
        flags.append("incomplete")
    sums = ["-"] * 5
    if label != "own600":
        for u, v in selected:
            require([k["deadline"] for k in u] == [k["deadline"] for k in v], "Unmatched times")
        changes = [r - l for l, r in zip(pieces(a), pieces(b))]
        require(abs(changes[0] - sum(changes[1:])) < len(a) * 0.004, "Missing elapsed time")
        sums = [f"{v:.3f}" for v in changes]
    return [label, action, len(paired), len(a), len(b),
            *(f"{t:.3f}" for t in (x[0], y[0], x[1], y[1])), x[2], y[2], f"{change:.3f}",
            sum(v > 0 for v in paired), sum(v < 0 for v in paired), *sums, ",".join(flags) or "-"]


def rows(launches):
    require(len(launches) == 32, "Incomplete series")
    groups = {label: [] for label in ("fixed30", "bothFinished", "shared600", "own600")}
    for launch in launches:
        ends = [op["finish"] for _, op in launch]
        require(len(ends) == 2 and all(isfinite(t) and t > 120 for t in ends), "Invalid finish")
        # Check that an unobserved 33rd deadline cannot belong to either 600 ms window.
        require(max(ends) + 600 <= 40 + 32 * 80, "Incomplete 600 ms coverage in first 32 keys")
        for label, group in groups.items():
            def include(due, end):
                if label == "own600":
                    return end <= due < end + 600
                if label == "shared600":
                    return max(ends) <= due < min(ends) + 600
                return label == "fixed30" or due >= max(ends)
            group.append([[k for k in keys[2:] if include(k["deadline"], op["finish"])]
                          for keys, op in launch])
    for label, pairs in groups.items():
        for action in ("all", "return", "backspace"):
            yield compare(label, action, pairs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    table = list(rows(list(schedule["raw"](args.folder.resolve()))))
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow(HEADERS)
    writer.writerows(table)
    if args.check and any(row[-1] != "-" for row in table):
        print("Observed increases or incomplete coverage. Inspect the matched windows.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
