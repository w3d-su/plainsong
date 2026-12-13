from pathlib import Path
import csv
import math
import os
import statistics
import subprocess
import sys
import time


root = Path(__file__).resolve().parent
order = ("main", "original", "fixed", "fixed", "original", "main",
         "fixed", "main", "original", "original", "main", "fixed")
scenarios = ("heading", "letter", "lf", "return", "tail")


def run(arm, index):
    output = root / f"run-{index}-{arm}.log"
    args = ["xcrun", "xctest", "-XCTest", "AppBackedEditorPerformanceTests/testReviewTyping",
            str(root / arm / "PerformanceTests.xctest")]
    load = os.getloadavg()[0]
    print(index, arm, time.strftime("%H:%M:%S"), "load", round(load, 2), flush=True)
    with output.open("w") as log, output.with_suffix(".xctest.log").open("w") as diagnostics:
        log.write(f"LOAD {load:.2f}\n")
        log.flush()
        subprocess.run(args, cwd=root, stdout=log, stderr=diagnostics, check=True, timeout=90)


def collect(output, index, arm):
    lines = output.read_text(errors="replace").splitlines()
    assert "Executed 1 test, with 0 failures" in output.with_suffix(".xctest.log").read_text(), output
    rows = []
    for line in lines:
        if line.startswith("REVIEW384 "):
            _, scenario, action, position, update, display = line.split()
            rows.append((index, arm, lines[0].split()[1], scenario, action, int(position), float(update), float(display)))
    assert [(row[3], row[5]) for row in rows] == [(scenario, pos) for scenario in scenarios for pos in range(2, 26)]
    return rows


def summarize(rows):
    for scenario in scenarios:
        for action in ("insert", "delete", "both"):
            for arm in order[:3]:
                group = [row for row in rows if row[1] == arm and row[3] == scenario
                         and action in (row[4], "both")]
                updates = [row[6] for row in group]
                displays = sorted(row[7] for row in group)
                print(scenario, action, arm, len(group), *(round(value, 3) for value in (
                    statistics.median(updates), statistics.median(displays),
                    displays[math.ceil(0.95 * len(displays)) - 1], max(displays))),
                    sum(value >= 16 for value in displays))


if __name__ == "__main__":
    samples = []
    for launch, version in enumerate(order, 1):
        path = root / f"run-{launch}-{version}.log"
        if "--read" not in sys.argv:
            run(version, launch)
        samples.extend(collect(path, launch, version))
    with (root / "samples.tsv").open("w") as table:
        writer = csv.writer(table, delimiter="\t", lineterminator="\n")
        writer.writerow(["launch", "arm", "load1", "scenario", "action", "index", "update_ms", "display_ms"])
        writer.writerows(samples)
    summarize(samples)
