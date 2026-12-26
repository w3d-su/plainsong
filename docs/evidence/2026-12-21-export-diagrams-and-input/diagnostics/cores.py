"""Compare hosted work in the iteration before, during, and after short PDF export.

The diagnostic clock for core type is user plus system time, independent from the host timer.
These groups describe measured time, not cycle-based classification for release acceptance.
"""
from collections import Counter, defaultdict
import csv
import gzip
import json
from pathlib import Path
from statistics import median
import sys

from report import decode, p95, require


def main():
    base = Path(__file__).resolve().parent
    groups = defaultdict(list)
    sessions = set()
    actions = Counter()
    for series in ("cold", "sweep", "repeat", "lifetime", "shutdown"):
        archive = json.loads(gzip.decompress((base / (series + ".json.gz")).read_bytes()))
        for record in archive:
            sessions.add(record["sourceLogSHA256"])
            row = decode(record, series)
            finish = row["ops"]["pdf-keys"][4]
            fields = {}
            for sample in record["samples"]:
                parts = sample.split()
                if len(parts) > 4 and parts[1] == "key" and parts[2] in ("idle", "pdf"):
                    key = (parts[0], parts[2], int(parts[3]))
                    require(key not in fields, "Duplicate sample")
                    fields[key] = [float(value) for value in parts[4:]]
            for label in ("idle", "pdf"):
                for index in range(2, 32):
                    due, _, began, handler, _, update, shown, cpu = fields["obs", label, index]
                    calls, cursor, p, e, instructions, layouts, layout, _ = fields["lab", label, index]
                    require(calls == int(index % 2 == 0) and p + e > 0, "Missing counters")
                    phase = "idle"
                    if label == "pdf":
                        phase = "active" if due < finish else "end" if due < finish + 140 else "later"
                    role = "P" if p > e else "E" if e > p else "equal"
                    action = "Return" if calls else "Backspace"
                    actions[label, action] += 1
                    groups[phase, role, action].append(
                        (shown - due, began - due, handler, cursor, update - handler, cpu,
                         instructions / 1e6, layouts, layout)
                    )
    require(len(sessions) == 120 and len(actions) == 4 and set(actions.values()) == {1800},
            "Missing launch, key or control")
    out = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    out.writerow("phase majorityByTime action n latencyMs queueMs handlerMs cursorMs afterHandlerMs "
                 "cpuMs instructionsMillions layouts layoutMs p95Ms atLeast16".split())
    for key, values in sorted(groups.items()):
        deadlines = [entry[0] for entry in values]
        out.writerow([*key, len(values), *(f"{median(field):.3f}" for field in zip(*values)),
                      f"{p95(deadlines):.3f}", sum(n >= 16 for n in deadlines)])


if __name__ == "__main__":
    main()
