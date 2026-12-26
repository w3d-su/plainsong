"""Where did each late input arrive relative to the artifact? Keep every active input reaching 16 ms."""

import csv
from pathlib import Path
import runpy
import sys
import tempfile

from report import COMPARE, PAIRED, ORDER, require


def main():
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parent
    compare = runpy.run_path(str(COMPARE))
    paired = runpy.run_path(str(PAIRED))
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow("series launch arm product key action deadline total wait handler handlerCPU "
                    "ready finish beforeReady atPublication insidePair".split())
    with tempfile.TemporaryDirectory() as tmp:
        _, replay = compare["load_harness"](Path(tmp))
        for series in ORDER:
            _, launches = paired["read"](root / series, compare, replay)
            for i, (arm, record) in enumerate(launches):
                partner, parallel = launches[i ^ 1]
                require(arm != partner, "Pair lost its other arm")
                for event in record[2]:
                    name = event["label"]
                    if name not in ("pdf", "html") or event["total"] < 16:
                        continue
                    label = name + "-keys"
                    deadline = event["deadline"]
                    ready = record[3][label]["ready"]
                    finish = record[3][label]["finish"]
                    if deadline >= finish:
                        continue
                    matched = event["index"] >= 2 and deadline < parallel[3][label]["finish"]
                    metrics = [event[k] for k in ("deadline", "total", "wait", "handler", "handlerCPU")]
                    writer.writerow([series, i + 1, arm, name, event["index"], event["action"],
                                     *(f"{val:.3f}" for val in [*metrics, ready, finish, ready - deadline]),
                                     int(ready <= deadline), int(matched)])


if __name__ == "__main__":
    main()
