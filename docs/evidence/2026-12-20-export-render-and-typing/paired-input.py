"""Summarize matched deadlines by source size. Keep each launch pair intact for direction counts."""

import argparse
import csv
import gzip
import hashlib
import json
import math
from pathlib import Path
import runpy
from statistics import median
import sys
import tempfile


HERE = Path(__file__).resolve().parent
COMPARE = HERE.parent / "2026-12-15-pdf-export-input" / "compare.py"
METRICS = ("wait", "handler", "handlerCPU", "display", "cpu", "total")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def quantile95(values):
    return sorted(values)[math.ceil(0.95 * len(values)) - 1]


def read(directory, compare, replay):
    metadata = json.loads((directory / "manifest.json").read_bytes())
    archive = directory / "samples.txt.gz"
    digest = hashlib.sha256(gzip.decompress(archive.read_bytes())).hexdigest()
    require(digest == metadata["timingRecordsSHA256"], "Changed timing records")
    launches = compare["read_launches"](archive, replay)
    require(len(launches) == 8 and metadata["order"] == [arm for arm, _ in launches], "Wrong launch order")
    require(len(metadata["launches"]) == 8 and all(
        item["load"] <= metadata["maxLoad"] == 14 for item in metadata["launches"]
    ), "Ineligible launch")
    return metadata, launches


def paired_events(items, label):
    for index in range(0, len(items), 2):
        pair = dict(items[index:index + 2])
        cutoff = min(arm[3][label + "-keys"]["finish"] for arm in pair.values())

        def select(arm):
            return [key for key in pair[arm][2] if key["label"] == label and key["index"] >= 2
                    and key["deadline"] < cutoff]

        a, b = select("main"), select("pdf")
        require(a and [(k["deadline"], k["action"]) for k in a] == [(k["deadline"], k["action"]) for k in b],
                "Different sustained inputs")
        yield a, b


def summary(launches, size, writer):
    for label in ("pdf", "html"):
        paired = list(paired_events(launches, label))
        for key in ("both", "return", "backspace"):
            pairs = paired if key == "both" else [
                [[event for event in arm if event["action"] == key] for arm in pair] for pair in paired
            ]
            require(all(a and b for a, b in pairs), "Action missing from a matched launch")
            write_metrics(pairs, size, label, key, writer)


def write_metrics(pairs, size, label, key, writer):
    for metric in METRICS:
        def flatten(index):
            return [k[metric] for pair in pairs for k in pair[index]]

        a, b = flatten(0), flatten(1)
        paired = [y - x for x, y in zip(a, b)]
        slower = sum(median(k[metric] for k in y) > median(k[metric] for k in x) for x, y in pairs)
        stats = median(a), median(b), quantile95(a), quantile95(b), median(paired)
        writer.writerow([size, label, key, metric, len(a), *(f"{x:.3f}" for x in stats),
                         sum(t >= 16 for t in a), sum(t >= 16 for t in b), slower, len(pairs)])


def finish_summary(launches, size, writer):
    """The outer interval includes final checks, publication, cleanup and completion feedback."""
    for slot, task in enumerate(("pdf-keys", "pdf", "html-keys", "html"), 1):
        for arm in ("main", "pdf"):
            intervals, due = [], []
            for participant, record in launches:
                if participant != arm:
                    continue
                operation = record[3][task]
                ready, end = operation["ready"], operation["finish"]
                require(0 < ready <= end, "Incomplete finish interval")
                intervals.append(end - ready)
                if task.endswith("-keys"):
                    due.extend(key for key in record[2]
                               if key["label"] == task[:-5] and ready <= key["deadline"] < end)
            require(len(intervals) * 2 == len(launches), "Unbalanced launch counts")
            times = min(intervals), median(intervals), max(intervals)
            writer.writerow([size, slot, task, "main" if arm == "main" else "fix", len(intervals),
                             *(f"{value:.3f}" for value in times), sum(value >= 16 for value in intervals),
                             len(due), sum(key["total"] >= 16 for key in due)])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--finish", action="store_true", help="Summarize preparation through operation completion")
    parser.add_argument("folders", type=Path, nargs="+")
    args = parser.parse_args()
    require(len(set(p.resolve() for p in args.folders)) == len(args.folders), "Duplicate series")
    compare = runpy.run_path(str(COMPARE))
    grouped = {"short": [], "full": []}
    identity = None
    with tempfile.TemporaryDirectory() as tmp:
        _, replay = compare["load_harness"](Path(tmp))
        for folder in args.folders:
            metadata, launches = read(folder, compare, replay)
            inputs = [metadata[k] for k in ("main", "integratedSourceSHA256", "tests", "fixture", "macOS", "xcode")]
            if identity is None:
                identity = inputs
            require(identity == inputs, "Mixed products, workloads or hosts")
            grouped["full" if metadata["fullPDF"] else "short"].extend(launches)
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    if args.finish:
        writer.writerow(["pdfSize", "slot", "task", "arm", "launches", "minMs", "medianMs", "maxMs",
                         "intervalsAtLeast16", "keysDueInside", "keysDueInsideAtLeast16"])
        for size, launches in grouped.items():
            if launches:
                finish_summary(launches, size, writer)
        return
    writer.writerow(["pdfSize", "product", "key", "measure", "inputsPerArm", "mainP50", "fixP50", "mainP95", "fixP95",
                     "medianPairedDelta", "mainAtLeast16", "fixAtLeast16", "pairsWithHigherMedian", "pairs"])
    for size, launches in grouped.items():
        if launches:
            summary(launches, size, writer)


if __name__ == "__main__":
    main()
