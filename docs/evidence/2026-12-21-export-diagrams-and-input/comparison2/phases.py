"""Locate the tails within the first 32 scheduled keys of each short PDF run."""

from collections import defaultdict
import csv
import math
from pathlib import Path
import runpy
from statistics import median
import sys
import tempfile

from report import COMPARE, ORDER, PAIRED, require


ARMS = ("main", "pdf")
BINS = ("early", "last160", "post0", "post160", "post320", "post480")
PHASES = ("paired-active", "paired-mixed", "paired-finished")
FIELDS = ("total", "wait", "handler", "remaining", "handlerCPU", "remainingCPU", "cpu", "waitCPU")
LATE_FIELDS = ("wait", "handler", "remaining", "cpu", "waitCPU")


def bin_name(offset):
    for name, upper in zip(BINS, (-160, 0, 160, 320, 480)):
        if offset < upper:
            return name
    return BINS[-1]


def collect(pair, groups):
    arms = dict(pair)
    require(len(pair) == 2 and set(arms) == set(ARMS), "Missing paired launch")
    ends = {arm: record[3]["pdf-keys"]["finish"] for arm, record in pair}
    for arm, record in pair:
        keys = [item for item in record[2] if item["label"] == "pdf"][:32]
        require(len(keys) == 32 and record[3]["pdf-keys"]["ready"] <= ends[arm], "Missing key or artifact")
        for index, key in enumerate(keys):
            due = 40 + 80 * index
            require(key["deadline"] == due and key["action"] == ("return" if index % 2 == 0 else "backspace"),
                    "Wrong key or deadline")
            require(abs(key["total"] - key["display"] - key["wait"]) < 0.002, "Missing dispatch delay")
            labels = ["all", "first2" if index < 2 else "sustained"]
            if index >= 2:
                labels.append(PHASES[sum(due >= finish for finish in ends.values())])
                labels.append(bin_name(due - ends[arm]))
            row = dict(key, remaining=key["display"] - key["handler"],
                       remainingCPU=key["cpu"] - key["handlerCPU"], waitCPU=key["display"] - key["cpu"])
            for name in labels:
                groups[name][arm].append(row)


def medians(records, names):
    return [f"{median(row[name] for row in records):.3f}" if records else "-" for name in names]


def emit(groups):
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow(["period", "product", "key", "n", "late", "p95", "max", *FIELDS,
                     "lateWait", "lateHandler", "lateRest", "lateCPU", "lateWallMinusCPU"])
    for period in ("all", "first2", "sustained", *PHASES, *BINS):
        for arm in ARMS:
            for choice in ("both", "return", "backspace"):
                rows = [r for r in groups[period][arm] if choice == "both" or r["action"] == choice]
                if not rows:
                    continue
                late = [row for row in rows if row["total"] >= 16]
                times = sorted(row["total"] for row in rows)
                p95 = times[math.ceil(.95 * len(times)) - 1]
                writer.writerow([period, arm, choice, len(rows), len(late), f"{p95:.3f}", f"{times[-1]:.3f}",
                                 *medians(rows, FIELDS), *medians(late, LATE_FIELDS)])


def main():
    compare, paired = (runpy.run_path(str(path)) for path in (COMPARE, PAIRED))
    groups = defaultdict(lambda: defaultdict(list))
    with tempfile.TemporaryDirectory() as temp:
        _, replay = compare["load_harness"](Path(temp))
        for series in ORDER:
            if not series.startswith("short-"):
                continue
            _, launches = paired["read"](Path(__file__).resolve().parent / series, compare, replay)
            require(len(launches) == 8, "Incomplete series")
            for index in range(0, 8, 2):
                collect(launches[index:index + 2], groups)
    for arm in ARMS:
        require(len(groups["all"][arm]) == 1024, f"Missing {arm} samples")
        for split in (PHASES, BINS):
            require(sum(len(groups[name][arm]) for name in split) == 960, "Missing sustained samples")
    emit(groups)


if __name__ == "__main__":
    main()
