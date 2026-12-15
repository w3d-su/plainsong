import gzip
import math
import sys
from collections import defaultdict
from pathlib import Path
from statistics import median


def samples(logs):
    if not logs:
        with gzip.open(Path(__file__).with_name("samples.txt.gz"), "rt") as archive:
            yield from archive
        return
    for filename in logs:
        path = Path(filename)
        _, arm, launch = path.stem.split("-")
        log = path.read_text()
        if (arm not in ("before", "after") or "** TEST EXECUTE SUCCEEDED **" not in log
                or "EXPORT_INPUT load " not in log):
            raise ValueError(f"Unrecognized or incomplete run {path}")
        for line in log.splitlines():
            _, marker, record = line.partition("EXPORT_INPUT ")
            if marker:
                yield f"{launch} {arm} {record}\n"


def percentile95(values):
    return sorted(values)[math.ceil(0.95 * len(values)) - 1]


def summarize(rows, complete=False):
    exports = {}
    slices = defaultdict(list)
    keys = defaultdict(list)
    loads = {}
    products = defaultdict(list)
    for row in rows:
        launch, arm, kind, label, *fields = row.split()
        if kind == "load":
            if (launch, arm) in loads:
                raise ValueError(f"Duplicate launch {launch} {arm}")
            loads[launch, arm] = float(label)
        elif kind == "source":
            products[launch, arm].append(label)
        elif kind == "export":
            if (launch, arm, label) in exports:
                raise ValueError(f"Duplicate export {launch} {arm} {label}")
            exports[launch, arm, label] = list(map(float, fields))
        elif kind == "slice":
            slices[launch, arm, label].append(list(map(float, fields)))
        elif kind == "key":
            keys[launch, arm, label].append(list(map(float, fields)))

    if complete:
        order = "before after after before after before before after".split()
        if list(loads) != [(str(index), arm) for index, arm in enumerate(order, start=1)]:
            raise ValueError("Expected eight launches in replay order")
        product_order = products[next(iter(loads))]
        if sorted(product_order) != ["html", "pdf"] or any(products[key] != product_order for key in loads):
            raise ValueError("Expected the same two products in the same order in every launch")
        print("Export order", *product_order)
    windows = defaultdict(list)
    groups = defaultdict(list)
    traces = []
    pdf_peaks = []
    print("launch arm load product finish mainCPU maxSliceCPU maxSliceWall readyToFinish")
    for (launch, arm), load in loads.items():
        for product in ("html", "pdf"):
            index = launch, arm, product
            _, _, _, ready, finish, cpu, *_ = exports[index]
            peak_cpu = max(entry[2] for entry in slices[index])
            peak_wall = max(entry[1] for entry in slices[index])
            metrics = finish, cpu, peak_cpu, peak_wall, finish - ready
            windows[arm, product].append(metrics)
            print(launch, arm, round(load, 2), product, *(round(value, 3) for value in metrics))
        for label in ("idle", "html", "pdf"):
            finish = math.inf
            if label != "idle":
                inspected, sent, rendered, ready, finish, *_ = exports[launch, arm, label + "-keys"]
                phases = ((inspected, "beforeInspection"), (sent, "awaitingDispatch"),
                          (rendered, "rendering"), (ready, "afterRender"), (finish, "finishing"))
            events = keys[launch, arm, label]
            if len(events) < 32 or len(events) % 2 or (math.isfinite(finish) and 40 + 80 * len(events) < finish):
                raise ValueError(f"Missing scheduled events in {launch} {arm} {label}")
            backspaces = []
            active = []
            misses = defaultdict(list)
            for index, event in enumerate(events):
                position, delay, handler, _, update, display, cpu = event
                if index != position:
                    raise ValueError(f"Out-of-order event in {launch} {arm} {label}")
                deadline = 40 + 80 * index
                if deadline >= finish:
                    continue
                due = delay + display
                metrics = delay, handler, update, display, cpu, due
                groups[arm, label, "both"].append(metrics)
                groups[arm, label, "backspace" if index % 2 else "return"].append(metrics)
                if label != "idle":
                    phase = next(name for boundary, name in phases if deadline < boundary)
                    groups[arm, label, phase].append(metrics)
                if label == "pdf":
                    groups[arm, label, "preSend" if deadline < sent else "postSend"].append(metrics)
                    if index < 2:
                        groups[arm, label, "firstPair"].append(metrics)
                    active.append((due, index, deadline, delay, handler, display, cpu))
                if index % 2:
                    backspaces.append(due)
                if label != "idle" and due >= 16:
                    end = deadline + due
                    phase = "between"
                    if end < sent:
                        phase = "beforeSend"
                    elif end >= ready:
                        phase = "overlapFinal"
                    misses[phase].append(index)
            if label != "idle":
                traces.append((launch, arm, label, round(max(backspaces), 3), misses))
            if label == "pdf":
                pdf_peaks.append((launch, arm, sent, ready, finish, *max(active)))

    print("launch arm product worstBackspace indices>=16(beforeSend between overlapFinal)")
    for launch, arm, label, peak, misses in traces:
        print(launch, arm, label, peak, misses["beforeSend"], misses["between"], misses["overlapFinal"])
    print("PDF launch arm sent ready finish peakDue index deadline delay handler display keyCPU")
    for launch, arm, *fields in pdf_peaks:
        print("PDF", launch, arm, *(round(value, 3) for value in fields))
    print("arm product median(finish mainCPU maxSliceCPU maxSliceWall readyToFinish)")
    for group, records in windows.items():
        print(*group, *(round(median(column), 3) for column in zip(*records)))
    print("arm product key n delayP50 delayP95 delayMax handlerP50 displayP95 keyCPUP50 dueP50 dueP95 dueMax due>=16")
    for group, records in groups.items():
        delay, handler, _, display, cpu, due = zip(*records)
        metrics = (median(delay), percentile95(delay), max(delay), median(handler), percentile95(display),
                   median(cpu), median(due), percentile95(due), max(due))
        print(*group, len(records), *(round(value, 3) for value in metrics), sum(value >= 16 for value in due))


if __name__ == "__main__":
    if sys.argv[1:2] == ["--archive"]:
        records = list(samples(sys.argv[3:]))
        summarize(records, complete=True)
        Path(sys.argv[2]).write_bytes(gzip.compress("".join(records).encode(), mtime=0))
    elif sys.argv[1:2] == ["--samples"]:
        with gzip.open(sys.argv[2], "rt") as archive:
            summarize(archive, complete=True)
    else:
        summarize(samples(sys.argv[1:]), complete=len(sys.argv) == 1)
