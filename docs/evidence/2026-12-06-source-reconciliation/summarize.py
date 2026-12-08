import csv
from collections import defaultdict
from pathlib import Path
from statistics import median


results = defaultdict(list)
paths = sorted(Path(".").glob("measured-[1-8]-*.tsv"))
assert len(paths) == 8
with Path("samples.tsv").open("w") as output:
    writer = csv.writer(output, delimiter="\t", lineterminator="\n")
    writer.writerow(["round", "build", "units", "stale_edit", "sample", "elapsed_ns"])
    for path in paths:
        _, run, build = path.stem.split("-")
        with path.open() as stream:
            for size, shape, sample, elapsed in csv.reader(stream, delimiter="\t"):
                writer.writerow([run, build, size, shape, sample, elapsed])
                if int(sample) > 0:
                    results[int(size), shape, build].append(int(elapsed))
with Path("summary.tsv").open("w") as output:
    assert len(results) == 34
    writer = csv.writer(output, delimiter="\t", lineterminator="\n")
    writer.writerow(["units", "stale_edit", "build", "samples", "median_ms", "p95_ms"])
    for key, times in sorted(results.items()):
        assert len(times) == 20
        writer.writerow([*key, len(times), round(median(times) / 1e6, 6), round(sorted(times)[18] / 1e6, 6)])
