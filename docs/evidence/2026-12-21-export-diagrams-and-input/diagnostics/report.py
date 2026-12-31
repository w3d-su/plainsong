"""Check and summarize input diagnostics. These launches do not enter the release comparison."""

from collections import defaultdict
import csv
import gzip
import json
import math
from pathlib import Path
from statistics import median
import sys


def require(test, detail):
    if not test:
        raise ValueError(detail)


def p95(values):
    return sorted(values)[math.ceil(len(values) * 0.95) - 1]


def decode(row, series):
    probe, key, ops, marks, joins = {}, {}, {}, defaultdict(list), []
    windows, polls = defaultdict(list), {}
    preparation = []
    name = row["id"].split("-", 1)[1]
    mode, _, offset = name.partition("_")
    first = int(offset or 40)
    for sample in row["samples"]:
        fields = sample.split()
        if fields[0] == "phase":
            marks[fields[1]].append(int(fields[2]))
        elif fields[0] == "window":
            label, action, a, b = fields[1:]
            if action == "n":
                require(label not in polls and int(a) >= int(b) >= 0, "Wrong window counts")
                polls[label] = (int(a), int(b))
            else:
                require(action == "delay" and int(b) - int(a) > 1_000_000, "Wrong window probe")
                windows[label].append((int(a), int(b)))
        elif fields[:2] == ["lab", "prepare"]:
            begin, end, thread = map(int, fields[2:])
            require(thread == 0 and end > begin, "Preparation ran on main or had no duration")
            preparation.append((end - begin) / 1e6)
        elif fields[:2] == ["lab", "join"]:
            joins.append((int(fields[3]) - int(fields[2])) / 1e6)
        elif fields[:2] == ["obs", "export"]:
            ops[fields[2]] = list(map(float, fields[3:]))
        elif fields[1] == "key":
            idx = fields[2], int(fields[3])
            dst = probe if fields[0] == "lab" else key
            require(idx not in dst, "Duplicate key")
            dst[idx] = list(map(float, fields[4:]))
    require(len(joins) == len(ops) == 4 and len(preparation) == 1, "Missing export or preparation")
    require(set(probe) == set(key), "Unmatched timing")
    timed = series in ("cold", "sweep", "repeat", "lifetime", "shutdown")
    if timed:
        require(marks["appPolicy2"] and len(marks["appPolicy2"]) == 4, "Unexpected activation policy")
        require(len(marks["main"]) == 4 and len(marks["controller"]) == 4, "Missing renderer starts")
    rows = {}
    for label in ["pdf", "html", "idle"]:
        events = []
        start = 40 if label == "idle" else first
        indexed = sorted(k[1] for k in key if k[0] == label)
        require(len(indexed) >= 32 and indexed == list(range(len(indexed))), "Missing key")
        for i in indexed:
            calls, cursor, p, e, instructions, layouts, layout, update = probe[label, i]
            due, armed, began, handler, hcpu, hosted, shown, cpu = key[label, i]
            require(calls == int(i % 2 == 0), "Wrong cursor calls")
            require(due == start + 80 * i and began <= shown, "Wrong input schedule")
            events.append(dict(due=due, total=shown - due, hosted=shown - began, wait=began - due,
                               calls=calls, cursor=cursor, cpu=cpu, off=handler - hcpu, p=p, e=e))
        rows[label] = events
    for product in ("pdf", "html"):
        inspected, sent, rendered, ready, finish, cpu, omissions, size, *_ = ops[product + "-keys"]
        require(0 < inspected <= sent <= rendered <= ready <= finish and size > 0, "Incomplete export")
        require(omissions == (160 if product == "pdf" else 1274), "Wrong fixture")
        if timed:
            launch, = marks[product + "-keys"]
            before, = marks["k" + product + "0"]
            require(abs((before - launch) / 1e6 - rows[product][0]["wait"] - first) < 5, "Wrong cursor origin")
    if series in ("lifetime", "shutdown"):
        for phase in ("received", "verified", "notified", "invalidate", "invalidated", "exit"):
            require(len(marks[phase]) == 4, f"Missing {phase}")
        require(set(polls) == set(ops), "Missing window probe")
    if series == "shutdown":
        require(len(marks["didRender"]) == 4 and not marks.get("fallback"), "Incomplete renderer exit")
        for label in ops:
            start, = marks[label]
            end, = marks["end-" + label]
            done, = [t for t in marks["didRender"] if start < t < end]
            exiting, = [t for t in marks["exit"] if start < t < end]
            observed, = [t for t in marks["notified"] if start < t < end]
            require(done <= exiting <= observed and end >= exiting + 45_000_000, "Partial shutdown sample")
    return dict(mode=mode, offset=first, records=rows, preparation=preparation[0], join=joins[0],
                ops=ops, marks=marks, windows=windows, polls=polls)


def describe(series, mode, rows, name, writer):
    active = []
    for row in rows:
        cutoff = row["ops"][name + "-keys"][4]
        active.extend(k for k in row["records"][name][2:] if k["due"] < cutoff)
    first = [r["records"][name][0] for r in rows]
    ready = [r["ops"][name + "-keys"] for r in rows]
    values = (median(ops[4] for ops in ready), median(ops[4] - ops[3] for ops in ready),
              median(r["preparation"] for r in rows), max(r["join"] for r in rows))
    result = [series, mode, name, len(rows), *(f"{v:.4f}" for v in values)]
    for group, field in ((first, "total"), (first, "cursor"), (active, "total"),
                         (active, "hosted"), (active, "cpu"), (active, "wait"),
                         ([x for x in active if x["calls"] == 1], "cursor")):
        v = [x[field] for x in group]
        result.extend([f"{median(v):.3f}", f"{p95(v):.3f}"])
    writer.writerow([*result, len(active), sum(x["total"] >= 16 for x in active)])


def main():
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    fields = ["first", "firstCursor", "sustained", "hosted", "cpu", "wait", "returnCursor"]
    writer.writerow(["series", "mode", "product", "processes", "finishMedian", "postReadyMedian",
                     "preparationMedian", "firstJoinMax",
                     *(x + q for x in fields for q in ["Median", "P95"]), "sustainedCount", "sustainedAtLeast16"])
    for name, n in (("activity", 4), ("qos", 12), ("launch", 9), ("cold", 24), ("sweep", 40),
                    ("repeat", 8), ("lifetime", 16), ("shutdown", 32)):
        folder = Path(__file__).resolve().parent
        archive = json.loads(gzip.decompress((folder / f"{name}.json.gz").read_bytes()))
        require(len({r["sourceLogSHA256"] for r in archive}) == len(archive) == n, "Repeated or missing launch")
        modes = defaultdict(list)
        for record in archive:
            row = decode(record, name)
            modes[row["mode"]].append(row)
        if name == "sweep":
            require(set(modes) == {"normal", "preflight", "skip", "preSkip"}, "Different sweep")
            require(all(sorted(r["offset"] for r in group) == list(range(8, 81, 8))
                        for group in modes.values()), "Missing offsets")
        if name in ("repeat", "lifetime"):
            target = [40, 64] if name == "repeat" else [40, 40, 56, 56]
            require(len(modes) == 4 and all(sorted(r["offset"] for r in group) == target
                                           for group in modes.values()), "Wrong repeat")
        if name == "shutdown":
            require(set(modes) == {"skip", "terminate", "drain", "drainTerminate"}, "Wrong exit modes")
            require(all(sorted(r["offset"] for r in group) == [8, 16, 24, 32, 40, 56, 64, 72]
                        for group in modes.values()), "Wrong shutdown offsets")
        for mode, rows in modes.items():
            for product in ("pdf", "html"):
                describe(name, mode, rows, product, writer)


if __name__ == "__main__":
    main()
