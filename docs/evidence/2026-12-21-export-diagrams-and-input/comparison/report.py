"""Replay all deadlines and end-to-end costs with the previous release probe and matching rule."""

import argparse
import csv
from collections import defaultdict
import hashlib
import math
from pathlib import Path
import runpy
from statistics import median
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
EVIDENCE = HERE.parents[1]
PAIRED = EVIDENCE / "2026-12-20-export-render-and-typing/paired-input.py"
COMPARE = EVIDENCE / "2026-12-15-pdf-export-input/compare.py"
ORDER = "short-1 short-2 full-1 short-3 short-4 full-2 short-5 short-6 full-3 short-7 short-8".split()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def quantiles(values):
    return (f"{median(values):.3f}", f"{sorted(values)[math.ceil(0.95 * len(values)) - 1]:.3f}")


def select(keys, label, finish):
    events = [k for k in keys if k["label"] == label and k["deadline"] < finish]
    return {"all": events, "firstPair": events[:2], "sustained": events[2:]}


def summarize(rows, size, table, late):
    for arm in ("main", "pdf"):
        records = [r for name, r in rows if name == arm]
        for label in ("idle", "pdf", "html"):
            groups = defaultdict(list)
            for record in records:
                series, index, keys, tasks = record
                finish = math.inf if label == "idle" else tasks[label + "-keys"]["finish"]
                for group, events in select(keys, label, finish).items():
                    groups[group].extend(events)
                    if group == "all" and label != "idle":
                        for k in events:
                            if k["total"] >= 16:
                                metrics = ["deadline", "armed", "start", "wait", "handler", "handlerCPU", "display",
                                           "cpu", "total"]
                                late.writerow([series, index, arm, label, k["index"], k["action"],
                                               *(f"{k[field]:.3f}" for field in metrics)])
            for group, events in groups.items():
                stats = [quantiles([k[metric] for k in events]) for metric in ("wait", "display", "total")]
                table.writerow([size, arm, label, group, len(records), len(events),
                                *(v for q in stats for v in q), sum(k["total"] >= 16 for k in events),
                                f"{max(k['total'] for k in events):.3f}"])


def costs(name, rows, table):
    for label in ("pdf-keys", "pdf", "html-keys", "html"):
        for arm in ("main", "pdf"):
            ops = [rec[3][label] for participant, rec in rows if participant == arm]
            fields = ("admitted", "inspected", "sent", "rendered", "ready", "finish")
            post = [op["finish"] - op["ready"] for op in ops]
            table.writerow([name, arm, label, len(ops), *(f"{median(op[k] for op in ops):.3f}" for k in fields),
                            f"{median(post):.3f}", f"{max(post):.3f}", sum(t >= 16 for t in post)])


def writer(handle, heading):
    out = csv.writer(handle, delimiter="\t", lineterminator="\n")
    out.writerow(heading.split())
    return out


def generate(inputs, dest, order):
    folders = [inputs / name for name in order]
    for option, output in [([], "paired.tsv"), (["--finish"], "finish.tsv")]:
        content = subprocess.check_output([sys.executable, "-B", PAIRED, *option, *folders])
        (dest / output).write_bytes(content)
    compare = runpy.run_path(str(COMPARE))
    paired = runpy.run_path(str(PAIRED))
    seen = set()
    grouped = defaultdict(list)
    identity = None
    with tempfile.TemporaryDirectory() as tmp, (dest / "active.tsv").open("w") as active, \
            (dest / "costs.tsv").open("w") as latency, (dest / "late.tsv").open("w") as out:
        _, replay = compare["load_harness"](Path(tmp))
        table = writer(active, "size arm product interval launches n waitMedian waitP95 hostedMedian hostedP95 "
                               "dueMedian dueP95 dueAtLeast16 dueMax")
        details = writer(latency, "series arm product launches admitted inspected sent rendered ready finish "
                                  "postReadyMedian postReadyMax postReadyAtLeast16")
        late = writer(out, "series launch arm product key action deadline armed start wait handler handlerCPU "
                           "hosted cpu dueToDisplay")
        for folder in folders:
            meta, launches = paired["read"](folder, compare, replay)
            require(meta["fullPDF"] == folder.name.startswith("full"), "Wrong series size")
            require(meta["prebuiltReplay"]["initialEntryLoad"] <= 6, "Ineligible entry")
            stamp = [meta[key] for key in ("products", "harness", "integratedTree", "mainSourceSHA256", "order")]
            if identity is None:
                identity = stamp
            require(stamp == identity and meta["harness"] == compare["G"], "Mixed builds or harness")
            require([r["arm"] for r in meta["launches"]] == compare["ORDER"], "Wrong build order")
            require(len(meta["tests"]) == 38, "Changed test set")
            for launch in meta["launches"]:
                require(launch["sha256"] not in seen, "Reused launch")
                seen.add(launch["sha256"])
            size = folder.name.split("-")[0]
            for i, (arm, record) in enumerate(launches, 1):
                grouped[size].append((arm, (folder.name, i, record[2], record[3])))
            costs(folder.name, launches, details)
        for size, rows in grouped.items():
            summarize(rows, size, table, late)
    require(len(seen) == len(order) * 8, "Incomplete series")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inputs", type=Path, default=HERE)
    parser.add_argument("--pilot", action="store_true")
    parser.add_argument("--output", type=Path, help="Create a new report directory. Omit to verify archived tables.")
    args = parser.parse_args()
    src = args.inputs / "pilot" if args.pilot else args.inputs
    order = ORDER[:1] if args.pilot else ORDER
    with tempfile.TemporaryDirectory() as scratch:
        dest = args.output or Path(scratch)
        if args.output:
            dest.mkdir()
        generate(src, dest, order)
        for path in sorted(dest.glob("*.tsv")):
            if not args.output:
                require((src / path.name).read_bytes() == path.read_bytes(), f"Changed {path.name}")
            print(hashlib.sha256(path.read_bytes()).hexdigest(), path.name)


if __name__ == "__main__":
    main()
