"""Supplementary launch-pair variation. No cutoffs or exclusions beyond the existing matching rule."""

import csv
import random
import runpy
from statistics import median
import sys
import tempfile
from pathlib import Path

from report import COMPARE, ORDER, PAIRED, require


def sample(draws, metric, quantile):
    return quantile([value for pair in draws for value in pair[1][metric]]) - quantile(
        [value for pair in draws for value in pair[0][metric]]
    )


def estimate(writer, size, label, action, matches, paired, resamples):
    def values(arm):
        keys = [k for k in arm if action == "both" or k["action"] == action]
        require(bool(keys), "Missing action")
        return {metric: [k[metric] for k in keys] for metric in ("display", "total")}

    rows = [[values(a), values(b)] for a, b in matches]
    # Sample the two adjacent launches together. Keep their full matched event set intact.
    for metric in ("total", "display"):
        for name, stat in [("p50", median), ("p95", paired["quantile95"])]:
            delta = sample(rows, metric, stat)
            variation = sorted(sample([rows[i] for i in indices], metric, stat) for indices in resamples)
            slower = sum(sample([row], metric, stat) > 0 for row in rows)
            writer.writerow([size, label, action, metric, name, len(rows), slower,
                             *(f"{val:.3f}" for val in [delta, variation[249], variation[9749]])])


def main():
    src = Path(sys.argv[1]).resolve() if len(sys.argv) == 2 else Path(__file__).resolve().parent
    compare = runpy.run_path(str(COMPARE))
    paired = runpy.run_path(str(PAIRED))
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow("size product action metric quantile pairs slowerPairs delta q025 q975".split())
    with tempfile.TemporaryDirectory() as tmp:
        _, replay = compare["load_harness"](Path(tmp))
        for size, count in (("short", 32), ("full", 12)):
            records = []
            for series in ORDER:
                if series.startswith(size):
                    meta, launches = paired["read"](src / series, compare, replay)
                    require(meta["fullPDF"] == (size == "full"), "Mismatched fixture")
                    records.extend(launches)
            require(len(records) == 2 * count, "Incomplete series")
            rng = random.Random(396)
            resamples = [rng.choices(range(count), k=count) for _ in range(10_000)]
            for label in ("pdf", "html"):
                matches = list(paired["paired_events"](records, label))
                for action in ("both", "return", "backspace"):
                    estimate(writer, size, label, action, matches, paired, resamples)


if __name__ == "__main__":
    main()
