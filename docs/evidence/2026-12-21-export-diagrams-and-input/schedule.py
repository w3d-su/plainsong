"""Check every paired key on the fixed schedule and describe per-launch completion windows."""

import csv
from math import ceil, comb
from pathlib import Path
import runpy
from statistics import median
import sys
import tempfile


def require(test, message):
    if not test:
        raise ValueError(message)


def sign_p(negative, positive):
    """Two-sided exact sign probability. Ties do not contribute to n."""
    n = negative + positive
    k = min(negative, positive)
    return min(1.0, 2 * sum(comb(n, i) for i in range(k + 1)) / 2 ** n)


def raw(folder):
    module = runpy.run_path(str(folder / "report.py"))
    compare, paired = (runpy.run_path(str(module[key])) for key in ("COMPARE", "PAIRED"))
    with tempfile.TemporaryDirectory() as temp:
        _, replay = compare["load_harness"](Path(temp))
        for series in module["ORDER"]:
            if not series.startswith("short-"):
                continue
            _, launches = paired["read"](folder / series, compare, replay)
            require(len(launches) == 8, series)
            for index in range(0, 8, 2):
                runs = dict(launches[index:index + 2])
                require(set(runs) == {"main", "pdf"}, series)
                samples = []
                for arm in ("main", "pdf"):
                    _, _, events, operations = runs[arm][:4]
                    operation = operations["pdf-keys"]
                    require(operation["finish"] >= operation["ready"], "Invalid publication interval")
                    keys = [k for k in events if k["label"] == "pdf"][:32]
                    require(len(keys) == 32, "Truncated short PDF")
                    for i, key in enumerate(keys):
                        require(key["deadline"] == 40 + 80 * i and key["action"] == ("return", "backspace")[i % 2],
                                "Mismatched key schedule")
                        require(abs(key["total"] - key["display"] - key["wait"]) < 0.002, "Missing queue time")
                    samples.append((keys, operation))
                yield samples


def summary(keys):
    values = sorted(k["total"] for k in keys)
    if not values:
        return [0, "-", "-", "-"]
    return [len(values), f"{median(values):.3f}", f"{values[ceil(.95 * len(values)) - 1]:.3f}",
            sum(t >= 16 for t in values)]


def line(writer, scope, period, pairs):
    a, b = (sum((item[i] for item in pairs), []) for i in range(2))
    compared = [(median(k["total"] for k in x), median(k["total"] for k in y)) for x, y in pairs if x and y]
    deltas = [v - u for u, v in compared]
    slower = sum(z > 0 for z in deltas)
    faster = sum(z < 0 for z in deltas)
    lost = sum(u < 16 <= v for u, v in compared)
    gained = sum(v < 16 <= u for u, v in compared)
    extra = ["-"] * 6
    if scope == "scheduled" and period >= 200:
        require(len(compared) == 32 and len(a) == len(b) == 32, "Incomplete scheduled pairs")
        p = sign_p(faster, slower)
        q = sign_p(gained, lost)
        blocks = [median(deltas[i:i + 4]) for i in range(0, 32, 4)]
        extra = [f"{v:.8g}" for v in (p, min(1, p * 30), q, min(1, q * 30))]
        extra.extend([sum(z > 0 for z in blocks), sum(z < 0 for z in blocks)])
    writer.writerow([scope, period, *summary(a), *summary(b), len(compared), faster, slower,
                     f"{median(deltas):.3f}" if deltas else "-", gained, lost, *extra])


def main(folder):
    launches = list(raw(folder))
    require(len(launches) == 32, "Expected eight complete short series")
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow("scope startMs mainN mainP50 mainP95 mainLate candidateN candidateP50 candidateP95 candidateLate "
                    "pairedLaunches faster slower pairedMedianDelta priorLateOnly candidateLateOnly "
                    "pSign pSign30 pDiscordant pDiscordant30 slowerBlocks fasterBlocks".split())
    for i in range(32):
        line(writer, "scheduled", 40 + i * 80, [[[keys[i]] for keys, _ in launch] for launch in launches])
    # Each arm uses its own callback. Per-launch medians prevent launches with two
    # keys in a bin from getting twice the weight of launches with one.
    for mark in ("ready", "finish"):
        for start in range(-200, 600, 100):
            line(writer, mark, start, [[[k for k in keys[2:] if start <= k["deadline"] - op[mark] < start + 100]
                                        for keys, op in launch] for launch in launches])
        for start, end in ((-200, 0), (0, 600)):
            line(writer, mark + "-window", start, [[[k for k in keys[2:] if start <= k["deadline"] - op[mark] < end]
                                                    for keys, op in launch] for launch in launches])


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
