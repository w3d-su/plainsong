"""Pair Return key cursor requests with independent WindowServer round trips and child lifetime."""

import argparse
import csv
import gzip
import json
from pathlib import Path
import sys

from report import decode, require


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("series", choices=["lifetime", "shutdown"], nargs="?", default="lifetime")
    series = parser.parse_args().series
    data = json.loads(gzip.decompress(Path(__file__).with_name(f"{series}.json.gz").read_bytes()))
    shutdown = series == "shutdown"
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    extra = ["didRenderMs", "drainMs", "notifyMs", "teardownDelayMs"] if shutdown else []
    writer.writerow("id product activeInputs polls hits slowPolls slowestMs firstSlowMs startupDelayMs "
                    "afterExitDelayMs blockedReturns overlappingReturns blockedMaxMs endToEndMaxMs "
                    "startMs receivedMs invalidateMs exitMs notifiedMs verifiedMs finishMs".split() + extra)
    require(len(data) == (32 if shutdown else 16), "Incomplete series")
    for record in data:
        row = decode(record, series)
        for label in (("pdf-keys", "pdf", "html-keys", "html") if shutdown else ("pdf-keys", "html-keys")):
            product = label.removesuffix("-keys")
            marks = row["marks"]
            start, = marks[label]
            end, = marks["end-" + label]
            polls, hits = row["polls"][label]
            delays = row["windows"][label]
            phases = ["main", "received", "invalidate", "exit", "notified", "verified"]
            times = {}
            for phase in phases:
                times[phase], = [x for x in marks[phase] if start < x < end]

            def maximum(items):
                return max(((b - a) / 1e6 for a, b in items), default=0)

            def number(x):
                return f"{x:.3f}"

            def relative(x):
                return number((x - start) / 1e6)

            finish = row["ops"][label][4]
            keys = [v for v in row["records"][product] if label.endswith("-keys") and v["due"] < finish]
            blocked, overlaps = [], []
            for i, k in enumerate(keys):
                if k["cursor"] < 1:
                    continue
                t, = marks[f"k{product}{i}"]
                blocked.append(k["cursor"])
                if any(a < t + k["cursor"] * 1e6 and t < b for a, b in delays):
                    overlaps.append(i)
            after = [(a, b) for a, b in delays if b > times["exit"]]
            details = []
            if shutdown:
                rendered, = [t for t in marks["didRender"] if start < t < end]
                cutoff = times["exit"] + 45_000_000
                after = [(a, b) for a, b in after if a < cutoff]
                teardown = [(a, b) for a, b in delays if b > rendered and a < cutoff]
                details = [relative(rendered), number((times["exit"] - rendered) / 1e6),
                           number((times["notified"] - times["exit"]) / 1e6), number(maximum(teardown))]
            setup = [(a, b) for a, b in delays if a < start + 250_000_000]
            writer.writerow([record["id"], label if shutdown else product, len(keys), polls, hits,
                             len(delays), number(maximum(delays)),
                             relative(delays[0][0]) if delays else "-", number(maximum(setup)), number(maximum(after)),
                             len(blocked), len(overlaps), number(max(blocked, default=0)),
                             number(max(k["total"] for k in keys)) if keys else "-",
                             *(relative(times[p]) for p in phases),
                             number(finish), *details])


if __name__ == "__main__":
    main()
