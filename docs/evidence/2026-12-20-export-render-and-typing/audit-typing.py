"""Independently replay the four default Release E9 reports from each supplied archive."""

import argparse
from collections import Counter
import gzip
import hashlib
import json
import math
from pathlib import Path
import statistics

PREFIX = b"E9 TYPING JSON "
STRATA = {"sameDocument": ["firstKeystroke"], "secondDocument": ["burstStart", "sustained"]}
GATES = ["coveragePasses", "isolationPasses", "budgetPasses"]
ROUNDS = 16


def distribution(values):
    data = sorted(values)
    n = len(data)
    return dict(count=n, median=statistics.median(data) if n else 0,
                p95=data[math.ceil(n * 0.95) - 1] if n else 0, max=data[-1] if n else 0,
                overBudgetShare=sum(x >= 16 for x in data) / n if n else 0)


def check_numbers(actual, expected):
    assert actual.keys() == expected.keys(), (actual, expected)
    assert all(math.isclose(v, expected[k], abs_tol=1e-8) for k, v in actual.items()), (actual, expected)


def draw_rounds():
    """SplitMix64. Swift's uniform draw on 0..<16 uses the high four bits."""
    state = 20261118
    mask = (1 << 64) - 1
    while True:
        state = (state + 0x9E3779B97F4A7C15) & mask
        z = state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & mask
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & mask
        yield (z ^ (z >> 31)) >> 60


def interval(control, active):
    def difference(indices):
        a = [x for i in indices for x in active[i]]
        b = [x for i in indices for x in control[i]]
        return statistics.median(a) - statistics.median(b) if a and b else None

    estimate = difference(range(ROUNDS))
    if estimate is None:
        return dict(estimate=0, lower=0, upper=0)
    generator = draw_rounds()
    draws = []
    for _ in range(200000):
        value = difference([next(generator) for _ in range(ROUNDS)])
        if value is not None:
            draws.append(value)
        if len(draws) == 10000:
            break
    assert len(draws) == 10000
    draws.sort()
    return dict(estimate=estimate, lower=draws[249], upper=draws[9749])


def check_comparison(comparison, control, active):
    name = comparison["stratum"]

    def included(position):
        return {"firstKeystroke": position == 0, "burstStart": position < 10, "sustained": position >= 10}[name]

    def select(groups):
        return [[k["handlerMilliseconds"] for k in group if included(k["position"])] for group in groups]

    idle, busy = select(control), select(active)
    a, b = distribution(sum(idle, [])), distribution(sum(busy, []))
    check_numbers(a, comparison["withoutExport"])
    check_numbers(b, comparison["duringExport"])
    diff = interval(idle, busy)
    check_numbers(diff, comparison["medianDifference"])
    contributing = sum(bool(x) for x in busy)
    assert contributing == comparison["roundsWithDuringSamples"]
    covered = min(sum(bool(x) for x in idle), contributing) >= 4
    share = b["overBudgetShare"] <= a["overBudgetShare"] + 0.01
    within = covered and diff["upper"] <= 1
    assert covered == comparison["covered"] and within == comparison["isolationPasses"]
    assert share == comparison["shareWithinMargin"]
    return dict(name=name, control=a, export=b, difference=diff, coverage=covered, sharePass=share)


def check_report(record):
    summary = record["summary"]
    scenario = summary["scenario"]
    assert summary["configuration"] == "Release" and summary["roundCount"] == ROUNDS
    rounds = record["rounds"]
    assert [r["index"] for r in rounds] == list(range(ROUNDS))
    assert [c["stratum"] for c in summary["comparisons"]] == STRATA[scenario]
    windows = record["windows"]
    assert [w["kind"] for w in windows] == ["export", "idle", "idle", "export"]
    warm = (windows[0]["durationMilliseconds"] + windows[3]["durationMilliseconds"]) / 2
    assert warm == summary["warmExportMilliseconds"]
    first_active = failures = touched = 0
    control, active, loads = [], [], []
    for index, r in enumerate(rounds):
        assert r["exportFirst"] == ((index % 2 == 0) == (index // 4 % 2 == 1))
        assert math.isclose(r["offsetMilliseconds"], warm * [0.05, 0.3, 0.55, 0.8][index % 4])
        export, idle = r["exportArm"], r["withoutExport"]
        loads.extend([r["loadBefore"], r["loadAfter"]])
        done = r["exportFinishedMilliseconds"]
        assert len(idle) == 30 and len(export) >= 3 and math.isfinite(done) and done > 0
        for arm in [export, idle]:
            assert [k["position"] for k in arm] == list(range(len(arm)))
            assert all(k["handlerMilliseconds"] >= 0 for k in arm)
            for k in arm:
                jitter = k["scheduledMilliseconds"] - r["offsetMilliseconds"] - k["position"] * 80
                assert -1e-6 <= jitter <= 40
        assert all(a["scheduledMilliseconds"] == b["scheduledMilliseconds"] for a, b in zip(export, idle))
        assert all(k["duringExport"] == (k["scheduledMilliseconds"] < done) for k in export)
        assert not any(k["duringExport"] for k in idle)
        assert sum(not k["duringExport"] for k in export) == 3
        touched += sum(not k["exportUntouched"] for k in export)
        first_active += int(export[0]["exportActiveAtStart"])
        cancel = scenario == "sameDocument" and export[0]["exportActiveAtStart"]
        failures += int(r["outcome"] != ("cancelledWithoutWriting" if cancel else "exported"))
        active.append([k for k in export if k["duringExport"]])
        control.append(idle)
    assert [min(loads), max(loads)] == summary["loadRange"]
    coverage = sum(bool(group) for group in active)
    assert first_active == summary["activeRounds"] and coverage == summary["roundsWithDuringSamples"]
    assert failures == summary["outcomeFailures"] and touched == summary["untouchedViolations"]
    first = distribution(k["handlerMilliseconds"] for group in active for k in group if k["position"] == 0)
    check_numbers(first, summary["firstKeystrokeDuringExport"])
    due = distribution(k["handlerMilliseconds"] + k["startDelayMilliseconds"] for group in active for k in group)
    check_numbers(due, summary["eventToUpdateDuringExport"])
    strata = [check_comparison(item, control, active) for item in summary["comparisons"]]
    g0 = not failures and not touched and first_active > 0 and coverage >= math.ceil(ROUNDS * 0.75)
    g1 = all(c["coverage"] and c["difference"]["upper"] <= 1 for c in strata)
    g2 = first["count"] > 0 and first["p95"] < 16 and all(c["coverage"] and c["sharePass"] for c in strata)
    assert [g0, g1, g2] == [summary[gate] for gate in GATES]
    return dict(activeRounds=first_active, coveredRounds=coverage, gates=[g0, g1, g2], first=first,
                dueToUpdate=due, load=summary["loadRange"], strata=strata,
                outcomes=dict(Counter(r["outcome"] for r in rounds)), warmMs=warm)


def audit(data):
    if not __debug__:
        raise ValueError("Use Python without optimization to run all assertions")
    results = {}
    for line in data.splitlines():
        if line.startswith(PREFIX):
            report = json.loads(line[len(PREFIX):])
            summary = report["summary"]
            key = summary["scenario"] + "." + summary["product"]
            assert key not in results
            results[key] = check_report(report)
    assert set(results) == {a + "." + b for a in STRATA for b in ["html", "pdf"]}
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="+", type=Path)
    for file in parser.parse_args().files:
        data = gzip.decompress(file.read_bytes())
        receipt = json.loads(file.with_suffix("").with_suffix(".json").read_text())
        result = audit(data)
        assert receipt["recordsSHA256"] == hashlib.sha256(data).hexdigest() and result == receipt["audit"]
        assert all(all(r["gates"]) for r in result.values()) == (receipt["exitCode"] == 0)
        for key, r in result.items():
            print(file.name, key, "G0/G1/G2", r["gates"], "first p95", r["first"]["p95"])
