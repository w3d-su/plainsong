"""Require one complete E9 record per workload and product, even if XCTest skipped the probe."""

import argparse
import json
import math
from pathlib import Path

STRATA = {"sameDocument": ["firstKeystroke", "afterCancellationKey"], "secondDocument": ["burstStart", "sustained"]}
PREFIX = "E9 TYPING JSON "


def verify_bursts(report, key, gated):
    active = covered = sustained = 0
    for record in report["rounds"]:
        control, arm = record["withoutExport"], record["exportArm"]
        finish = record["exportFinishedMilliseconds"]
        if len(control) != 30 or not arm or finish is None or not math.isfinite(finish) or finish <= 0:
            raise ValueError(f"Missing control, export or finish time for {key}")
        for burst in (control, arm):
            if [sample["position"] for sample in burst] != list(range(len(burst))):
                raise ValueError(f"Incomplete keystrokes for {key}")
            due = [sample["scheduledMilliseconds"] for sample in burst]
            if not all(math.isfinite(t) and t >= 0 for t in due) or any(a >= b for a, b in zip(due, due[1:])):
                raise ValueError(f"Invalid keystroke schedule for {key}")
        # Both bursts use the same jitter. Three keys after completion prove
        # the export arm was collected through the end, even on cancellation.
        during = [sample["scheduledMilliseconds"] < finish for sample in arm]
        if (len(during) - sum(during) != 3 or [sample["duringExport"] for sample in arm] != during
                or any(a["scheduledMilliseconds"] != b["scheduledMilliseconds"] for a, b in zip(arm, control))):
            raise ValueError(f"Incomplete or mismatched export deadlines for {key}")
        covered += int(any(during))
        sustained += int(sum(during) > 10)
        if not all(sample["exportUntouched"] for sample in arm):
            raise ValueError(f"Export changed during insertion for {key}")
        first = arm[0]["exportActiveAtStart"]
        active += int(first)
        if first and key[0] == "sameDocument" and len(arm) < 4:
            raise ValueError(f"Missing keystrokes after cancellation for {key}")
        expected = "cancelledWithoutWriting" if first and key[0] == "sameDocument" else "exported"
        if record["outcome"] != expected:
            raise ValueError(f"Unexpected export outcome for {key}")
    summary = report["summary"]
    if (not active or active != summary["activeRounds"] or not covered
            or covered != summary["roundsWithDuringSamples"]):
        raise ValueError(f"Missing active rounds for {key}")
    if gated and covered < math.ceil(len(report["rounds"]) * 0.75):
        raise ValueError(f"Insufficient E9 coverage for {key}")
    for comparison in summary["comparisons"]:
        count = sustained if comparison["stratum"] == "sustained" else covered
        if comparison["stratum"] == "afterCancellationKey":
            count = active
            if any(comparison[side]["count"] != 3 * count for side in ("duringExport", "withoutExport")):
                raise ValueError(f"Incomplete cancellation comparison for {key}")
            if gated and not comparison["duringExport"]["p95"] < 16:
                raise ValueError(f"Cancellation inputs over budget for {key}")
        if count != comparison["roundsWithDuringSamples"] or (gated and count < 4):
            raise ValueError(f"Insufficient or inconsistent stratum coverage for {key}")


def verify(lines, configuration, smoke, rounds):
    missing = {(scenario, product) for scenario in STRATA for product in ("html", "pdf")}
    expected_rounds = 2 if smoke else max(8, rounds)
    gated = configuration == "Release" and not smoke
    for line in lines:
        if not line.startswith(PREFIX):
            continue
        report = json.loads(line[len(PREFIX):])
        summary = report["summary"]
        key = summary["scenario"], summary["product"]
        if key not in missing or summary["configuration"] != configuration:
            raise ValueError(f"Unexpected E9 report {key}")
        missing.remove(key)
        if [item["stratum"] for item in summary["comparisons"]] != STRATA[key[0]]:
            raise ValueError(f"Wrong E9 strata for {key}")
        if (summary["roundCount"] != expected_rounds
                or [item["index"] for item in report["rounds"]] != list(range(expected_rounds))):
            raise ValueError(f"Incomplete E9 rounds for {key}")
        verify_bursts(report, key, gated)
        if summary["outcomeFailures"] or summary["untouchedViolations"]:
            raise ValueError(f"Failed E9 correctness for {key}")
        if gated and not all(
                summary[gate] is True for gate in ("coveragePasses", "isolationPasses", "budgetPasses")):
            raise ValueError(f"Failed E9 gates for {key}")
    if missing:
        raise ValueError(f"Missing E9 reports {sorted(missing)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("log", type=Path)
    parser.add_argument("configuration", choices=["Debug", "Release"])
    parser.add_argument("smoke", choices=["0", "1"])
    parser.add_argument("rounds", type=int)
    options = parser.parse_args()
    try:
        with options.log.open() as log:
            verify(log, options.configuration, options.smoke == "1", options.rounds)
    except (KeyError, TypeError, ValueError) as error:
        raise SystemExit(f"Invalid export typing evidence ({error})") from error
