import argparse
from collections import defaultdict
import gzip
import itertools
import json
import math
from pathlib import Path
import statistics

from inputs import FIXTURE_SHA, FOUR, PAIR, PINS, PROBES, require, sha


METHOD = "testReturnAndBackspaceDuringExport"
CASE = f"AppBackedEditorPerformanceTests/{METHOD}"
HOST = Path("Release/Plainsong.app")


def extract(log, host):
    text = log.read_text(errors="replace")
    case = f"Test Case '-[PerformanceTests.AppBackedEditorPerformanceTests {METHOD}]'"
    require(text.count(case + " started.") == text.count(case + " passed (") == 1
            and "Executed 1 test, with 0 failures" in text and "** TEST EXECUTE SUCCEEDED **" in text,
            f"Expected one successful named test in {log}")
    records = []
    for line in text.splitlines():
        for marker in ("EXPORT_INPUT ", "REVIEW384 "):
            if marker in line:
                require(line.count("EXPORT_INPUT ") + line.count("REVIEW384 ") == 1
                        and line.count(" END_SAMPLE") == 1, f"Incomplete or joined records in {log}")
                data, ending, _ = line.partition(marker)[2].partition(" END_SAMPLE")
                require(ending, f"Missing record terminator in {log}")
                records.append(("paced " if marker == "REVIEW384 " else "") + data)
    require(records and records[0].startswith("host /")
            and Path(records[0].removeprefix("host ")).resolve() == host.resolve(), f"Wrong test host in {log}")
    return records


def from_logs(directory):
    manifest = json.loads((directory / "manifest.json").read_bytes())
    require(manifest["pins"] == PINS and manifest["fixture"] == FIXTURE_SHA
            and all(manifest["tests"].get(name) == digest for name, digest in PROBES.items()), "Input mismatch")
    order = manifest["order"]
    require(order in (PAIR, FOUR) and [entry["arm"] for entry in manifest["launches"]] == order,
            "Incomplete launch manifest")
    matrix = "four" if order == FOUR else "pair"
    full = manifest["fullPDF"]
    records = [f"G1 {matrix} " + ("full" if full else "short")]
    for index, entry in enumerate(manifest["launches"], 1):
        arm = entry["arm"]
        log = directory / f"launch-{index:02}-{arm}.log"
        require(sha(log.read_bytes()) == entry["sha256"], f"Changed log {log}")
        rows = extract(log, Path(entry["host"]))
        parse(rows, arm, full)
        records.extend(f"{index} {arm} {row}" for row in rows)
    return ("\n".join(records) + "\n").encode()


def numbers(fields, count):
    values = list(map(float, fields))
    require(len(values) == count and all(math.isfinite(value) and value >= 0 for value in values),
            f"Invalid numeric fields {fields}")
    return values


def event(label, position, deadline, armed, start, handler, handler_cpu, update, end, cpu):
    display = round(end - start, 6)
    require(max(deadline, armed) <= start and handler <= display + 0.001 and update <= display + 0.001
            and 0 < handler_cpu <= cpu and display > 0, f"Invalid key timing {label} {position}")
    return dict(label=label, index=position, action="backspace" if position % 2 else "return",
                deadline=deadline, armed=armed, start=start, wait=round(start - deadline, 6),
                backlog=max(0, round(armed - deadline, 6)),
                handler=handler, handlerCPU=handler_cpu,
                update=update, display=display, cpu=cpu, end=end, total=round(end - deadline, 6))


def parse(records, arm, full):
    rows = iter(records)

    def take(prefix):
        row = next(rows, "")
        require(row == prefix or row.startswith(prefix + " "), f"Expected {prefix}, got {row!r}")
        return row[len(prefix):].split()

    host = next(rows, "")
    require(host.startswith("host /") and host.endswith(f"/{arm}/{HOST}"), f"Wrong host for {arm}")
    load, = numbers(take("run Release"), 1)
    keys = []
    for index in range(2, 26):
        action = "delete" if index % 2 else "insert"
        fields = take(f"paced return {action} {index}")
        update, display, handler, handler_cpu, cpu, updates, first, _, _, rest, _, _ = numbers(fields, 12)
        require(min(updates, first, rest) > 0, f"Missing hosted update or thread counters at {index}")
        keys.append(event("paced", index, 0, 0, 0, handler, handler_cpu, update, display, cpu))
    idle_load, size, editing = numbers(take("load"), 3)
    require(size == 1048962 and editing == 1048600, "Wrong typing workload")

    def scheduled(label):
        events = []
        while True:
            row = next(rows, "")
            if row == f"end {label} {len(events)}":
                break
            index = len(events)
            prefix = f"key {label} {index} "
            require(row.startswith(prefix), f"Missing {prefix} or end count, got {row!r}")
            values = numbers(row[len(prefix):].split(), 8)
            require(values[0] == 40 + 80 * index and (not events or values[1] >= events[-1]["end"]),
                    f"Bad schedule {label} {index}")
            events.append(event(label, index, *values))
        require(len(events) >= 32 and len(events) % 2 == 0, f"Incomplete {label} pairs")
        return events

    idle = scheduled("idle")
    require(len(idle) == 32, "Unexpected idle count")
    keys.extend(idle)
    exports = {}
    for product in ("pdf", "html"):
        short = product == "pdf" and not full
        require(take(f"source {product}") == [str(132076 if short else 1048962)], f"Wrong {product} size")
        events = scheduled(product)
        for label in (product + "-keys", product):
            fields = take(f"export {label}")
            inspected, sent, rendered, ready, finish, cpu, omissions, size, last_load, admitted, count = numbers(fields, 11)
            require(inspected <= sent <= rendered <= ready <= finish and 0 <= admitted <= finish
                    and omissions == (160 if short else 1274) and size > 0 and cpu > 0 and count > 0,
                    f"Invalid export {label}")
            slices = [numbers(take(f"slice {label}"), 3) for _ in range(int(fields[-1]))]
            require(all(start < finish and duration >= 2 for start, duration, _ in slices),
                    f"Invalid run-loop trace {label}")
            exports[label] = dict(admitted=admitted, inspected=inspected, sent=sent, rendered=rendered,
                                  ready=ready, finish=finish, cpu=cpu, size=size, load=last_load, slices=slices)
        operation = exports[product + "-keys"]
        finish = operation["finish"]
        require(120 < finish <= 40 + 80 * len(events), f"Missing export deadlines in {product}")
        for key in events:
            key["active"] = key["deadline"] < finish
            key["phase"] = "preSend" if key["deadline"] < operation["sent"] else "postSend"
        keys.extend(events)
    require(take("complete") == [] and next(rows, None) is None, "Incomplete or duplicate launch")
    return load, idle_load, keys, exports


def p95(values):
    return sorted(values)[math.ceil(len(values) * 0.95) - 1]


def show(*cells):
    print(*(round(value, 3) if isinstance(value, float) else value for value in cells), sep="\t")


def report(launches):
    groups = defaultdict(list)
    operations = defaultdict(list)
    show("launch", "arm", "entryLoad", "idleLoad", "product", "endLoad", "admitted", "inspected", "dispatch",
         "renderComplete", "prepared", "finish", "bytes", "soloCPU", "peakSliceWall", "peakSliceCPU")
    for number, (arm, (load, idle_load, keys, exports)) in enumerate(launches, 1):
        for label, operation in exports.items():
            solo = not label.endswith("-keys")
            slices = operation["slices"]
            show(number, arm, load, idle_load, label, operation["load"],
                 *(operation[name] for name in ("admitted", "inspected", "sent", "rendered", "ready", "finish", "size")),
                 operation["cpu"] if solo else "-", max(row[1] for row in slices), max(row[2] for row in slices))
            operations[arm, label].append(operation)
        for key in keys:
            if not key.get("active", True):
                continue
            label = key["label"]
            for action in ("both", key["action"]):
                groups[arm, label, "all", action].append(key)
                if "phase" in key:
                    groups[arm, label, key["phase"], action].append(key)
                    if key["index"] < 2:
                        groups[arm, label, "firstPair", action].append(key)
    show("arm", "product", "launches", "dispatchP50", "dispatchP95", "inspectToDispatchP50", "finishP50", "soloCPUP50")
    for (arm, label), windows in operations.items():
        sent = [entry["sent"] for entry in windows]
        show(arm, label, len(sent), statistics.median(sent), p95(sent),
             statistics.median(entry["sent"] - entry["inspected"] for entry in windows),
             statistics.median(entry["finish"] for entry in windows),
             "-" if label.endswith("-keys") else statistics.median(entry["cpu"] for entry in windows))
    show("arm", "workload", "selection", "key", "n", "armedLate", "waitP50", "waitP95", "waitMax", "handlerP50",
         "startToDisplayP50", "startToDisplayP95", "startToDisplayMax", "startToDisplay>=16", "cpuP50",
         "dueToDisplayP50", "dueToDisplayP95", "dueToDisplayMax", "dueToDisplay>=16")
    for group, events in groups.items():
        def stats(name):
            values = [key[name] for key in events]
            result = [statistics.median(values), p95(values), max(values)]
            if name != "wait":
                result.append(sum(value >= 16 for value in values))
            return result

        paced = group[1] == "paced"
        show(*group, len(events), "-" if paced else sum(key["backlog"] > 0 for key in events),
             *(["-"] * 3 if paced else stats("wait")),
             statistics.median(key["handler"] for key in events), *stats("display"),
             statistics.median(key["cpu"] for key in events), *(["-"] * 4 if paced else stats("total")))
    show("launch", "arm", "workload", "backspaces", "waitP95", "startToDisplayP95", "dueToDisplayP95",
         "worstIndex", "worstStartToDisplay", "worstDueToDisplay", "backspace>=16")
    for number, (arm, (_, _, keys, _)) in enumerate(launches, 1):
        for label in ("paced", "idle", "pdf", "html"):
            backspaces = [key for key in keys if key["label"] == label and key["action"] == "backspace"
                          and key.get("active", True)]
            worst = max(backspaces, key=lambda key: key["total"])
            paced = label == "paced"
            show(number, arm, label, len(backspaces), "-" if paced else p95([key["wait"] for key in backspaces]),
                 p95([key["display"] for key in backspaces]), "-" if paced else p95([key["total"] for key in backspaces]),
                 worst["index"], worst["display"], "-" if paced else worst["total"],
                 sum(key["total"] >= 16 for key in backspaces))
    show("launch", "arm", "workload", "key", "index", "deadline", "armed", "start", "end", "wait", "handler",
         "update", "startToDisplay", "cpu", "dueToDisplay", "deadlinePhase", "endPhase")
    for number, (arm, (_, _, keys, exports)) in enumerate(launches, 1):
        for key in keys:
            if not key.get("active", True) or (key["total"] < 16 and key["index"] >= 2):
                continue
            operation = exports.get(key["label"] + "-keys")
            end_phase = "-"
            if operation:
                end_phase = ("preSend" if key["end"] < operation["sent"] else
                             "beforeReady" if key["end"] < operation["ready"] else
                             "final" if key["end"] < operation["finish"] else "afterFinish")
            paced = key["label"] == "paced"
            show(number, arm, key["label"], key["action"], key["index"],
                 *(["-"] * 5 if paced else [key[name] for name in ("deadline", "armed", "start", "end", "wait")]),
                 key["handler"], key["update"], key["display"], key["cpu"], "-" if paced else key["total"],
                 key.get("phase", "-"), end_phase)


def read(archive):
    if archive.is_dir():
        logs = from_logs(archive)
        archive = archive / "samples.txt.gz"
        require(gzip.decompress(archive.read_bytes()) == logs, "Archive differs from the collected logs")
    with gzip.open(archive, "rt") as stream:
        version, matrix, size = next(stream).split()
        require(version == "G1" and matrix in ("pair", "four") and size in ("short", "full"), "Unknown experiment")
        order = FOUR if matrix == "four" else PAIR
        rows = (line.rstrip("\n").split(" ", 2) for line in stream)
        groups = itertools.groupby(rows, key=lambda row: row[:2])
        launches = []
        for index, arm in enumerate(order, 1):
            identity, records = next(groups, (None, []))
            require(identity == [str(index), arm], f"Missing or swapped launch {index} {arm}")
            launches.append((arm, parse([row[2] for row in records], arm, size == "full")))
        require(next(groups, None) is None, "Extra launches")
    return launches


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("archive", type=Path, help="evidence directory with original logs, or samples.txt.gz alone")
    report(read(parser.parse_args().archive))
