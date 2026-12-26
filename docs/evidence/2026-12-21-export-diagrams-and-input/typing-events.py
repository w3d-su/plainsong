"""Check what happened between scheduled insertion and the hosted update, including teardown.

This additional table cannot replace the E9 comparisons. The control arm has 30 keys.
For the second document the table reports all export positions, including positions
beyond the control and the three keys due after completion.
"""
import csv
import gzip
from hashlib import sha256
import json
from math import ceil, isfinite
from pathlib import Path
from statistics import median
import sys


def require(ok, context):
    if not ok:
        raise ValueError(context)


def distribution(times):
    if not times:
        return [0, "-", "-", "-", 0]
    values = sorted(times)
    return [len(values), f"{median(values):.3f}", f"{values[ceil(.95 * len(values)) - 1]:.3f}",
            f"{max(values):.3f}", sum(x >= 16 for x in values)]


def duration(sample):
    elapsed = sample["startDelayMilliseconds"] + sample["handlerMilliseconds"]
    require(isfinite(elapsed) and elapsed >= 0, "Invalid event time")
    return elapsed


def tabulate(folder, writer):
    for receipt in sorted(folder.glob("*.json")):
        report = json.loads(receipt.read_bytes())
        raw = gzip.decompress(receipt.with_suffix(".log.gz").read_bytes())
        require(sha256(raw).hexdigest() == report["recordsSHA256"], receipt)
        seen = set()
        for line in raw.splitlines():
            require(line.startswith(b"E9 TYPING JSON "), receipt)
            packet = json.loads(line[len(b"E9 TYPING JSON "):])
            key = packet["summary"]["scenario"], packet["summary"]["product"]
            require(key not in seen, key)
            seen.add(key)
            rounds = packet["rounds"]
            require([r["index"] for r in rounds] == list(range(16)), "Wrong round order")
            rows = {"active": [], "following": [], "end": [], "all": []}
            for row in rounds:
                arm, control = row["exportArm"], row["withoutExport"]
                require(len(control) == 30 and len(arm) >= 3, "Incomplete arms")
                require([k["position"] for k in arm] == list(range(len(arm))), "Omitted positions")
                require([k["position"] for k in control] == list(range(30)), "Omitted control")
                last = row["exportFinishedMilliseconds"]
                require(sum(not k["duringExport"] for k in arm) == 3, "Missing end of the burst")
                if key[0] == "sameDocument":
                    require(arm[0]["exportActiveAtStart"] and row["outcome"] == "cancelledWithoutWriting"
                            and len(arm) >= 4, "Missing cancellation")
                else:
                    require(row["outcome"] == "exported", "Wrong outcome")
                for i, event in enumerate(arm):
                    due = event["scheduledMilliseconds"]
                    require((due < last) == event["duringExport"], "Wrong finish marker")
                    ref = control[i] if i < len(control) else None
                    if ref is not None:
                        require(due == ref["scheduledMilliseconds"], "Mismatched due time")
                    pair = (event, ref)
                    rows["all"].append(pair)
                    rows["active" if event["duringExport"] else "end"].append(pair)
                    if 1 <= i <= 3:
                        rows["following"].append(pair)
            require(len(rows["end"]) == 48 and len(rows["following"]) == 48, "Missing teardown")
            for label, values in rows.items():
                targets = [duration(k) for k, _ in values]
                controls = [duration(k) for _, k in values if k is not None]
                delta = [duration(x) - duration(y) for x, y in values if y is not None]
                writer.writerow([receipt.stem, *key, label, *distribution(targets), *distribution(controls),
                                 f"{median(delta):.3f}" if delta else "-", sum(x > 0 for x in delta)])
        require(seen == {(s, p) for s in ("sameDocument", "secondDocument") for p in ("html", "pdf")}, receipt)


if __name__ == "__main__":
    out = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    out.writerow(("build scenario product scope exportN exportP50 exportP95 exportMax exportLate "
                  "controlN controlP50 controlP95 controlMax controlLate pairedChange50 slower").split())
    tabulate(Path(__file__).resolve().parent / "typing", out)
