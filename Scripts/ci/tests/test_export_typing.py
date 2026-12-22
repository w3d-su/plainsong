"""The E9 command must never accept a skipped, stale or incomplete probe."""

import json
from pathlib import Path
import runpy
import unittest

ROOT = Path(__file__).resolve().parents[3]
VERIFY = runpy.run_path(str(ROOT / "Scripts/verify-export-typing.py"))["verify"]


def records(count=16):
    for scenario, strata in [("sameDocument", ["firstKeystroke", "afterCancellationKey"]),
                             ("secondDocument", ["burstStart", "sustained"])]:
        for product in ["html", "pdf"]:
            active = 1 if scenario == "sameDocument" else 11
            yield {
                "summary": {
                    "product": product, "configuration": "Release", "scenario": scenario,
                    "roundCount": count, "activeRounds": count, "roundsWithDuringSamples": count,
                    "outcomeFailures": 0, "untouchedViolations": 0,
                    "comparisons": [{"stratum": item, "roundsWithDuringSamples": count,
                                     "withoutExport": {"count": 3 * count},
                                     "duringExport": {"count": 3 * count, "p95": 5}} for item in strata],
                    "coveragePasses": True, "isolationPasses": True, "budgetPasses": True,
                },
                "rounds": [{
                    "index": index,
                    "withoutExport": [{"position": i, "scheduledMilliseconds": i * 80} for i in range(30)],
                    "exportArm": [{"position": i, "scheduledMilliseconds": i * 80, "duringExport": i < active,
                                   "exportActiveAtStart": i < active, "exportUntouched": True}
                                  for i in range(active + 3)],
                    "exportFinishedMilliseconds": active * 80,
                    "outcome": "cancelledWithoutWriting" if scenario == "sameDocument" else "exported",
                } for index in range(count)],
            }


def log(reports):
    yield "XCTest output\n"
    for report in reports:
        yield "E9 TYPING JSON " + json.dumps(report) + "\n"


class ExportTypingTests(unittest.TestCase):
    def test_all_four_reports_are_required_exactly_once(self):
        reports = list(records())
        VERIFY(log(reports), "Release", False, 16)
        for partial in [[], reports[:2], reports[1:], reports + reports[:1], list(records(8))]:
            with self.assertRaises(ValueError):
                VERIFY(log(partial), "Release", False, 16)
        reports[-1]["rounds"][-1]["index"] = 0
        with self.assertRaises(ValueError):
            VERIFY(log(reports), "Release", False, 16)

    def test_missing_or_late_cancellation_inputs_fail_release(self):
        for change in ({"p95": 16}, {"count": 47}):
            reports = list(records())
            reports[0]["summary"]["comparisons"][1]["duringExport"].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                VERIFY(log(reports), "Release", False, 16)
        reports = list(records())
        reports[1]["summary"]["comparisons"].pop()
        with self.assertRaises(ValueError):
            VERIFY(log(reports), "Release", False, 16)

    def test_sustained_coverage_and_release_gates_cannot_disappear(self):
        for change in [{"comparisons": [{"stratum": "burstStart"}]}, {"coveragePasses": False},
                       {"isolationPasses": False}, {"budgetPasses": False}, {"configuration": "Debug"}]:
            reports = list(records())
            reports[-1]["summary"].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                VERIFY(log(reports), "Release", False, 16)

    def test_complete_summary_cannot_hide_truncated_samples_or_unexpected_publication(self):
        for change in [{"withoutExport": []}, {"exportArm": []}, {"outcome": "exported"},
                       {"exportFinishedMilliseconds": None}]:
            reports = list(records())
            reports[0]["rounds"][0].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                VERIFY(log(reports), "Release", False, 16)
        reports = list(records())
        reports[-1]["rounds"][0]["exportArm"][2]["exportUntouched"] = False
        with self.assertRaises(ValueError):
            VERIFY(log(reports), "Release", False, 16)

    def test_raw_deadlines_and_coverage_must_support_the_summary(self):
        for fault in ("short-tail", "mislabeled", "different-jitter", "no-sustained", "late-finish"):
            reports = list(records())
            rounds = reports[-1]["rounds"]
            if fault == "short-tail":
                rounds[0]["exportArm"].pop()
            elif fault == "mislabeled":
                rounds[0]["exportArm"][-1]["duringExport"] = True
            elif fault == "different-jitter":
                rounds[0]["withoutExport"][1]["scheduledMilliseconds"] += 1
            elif fault == "no-sustained":
                for item in rounds:
                    item["exportArm"].pop()
                    item["exportArm"][10]["duringExport"] = False
                    item["exportFinishedMilliseconds"] = 800
                reports[-1]["summary"]["comparisons"][-1]["roundsWithDuringSamples"] = 0
            else:
                rounds[0]["exportFinishedMilliseconds"] = float("inf")
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                VERIFY(log(reports), "Release", False, 16)

    def test_smoke_still_requires_correct_outcomes(self):
        reports = list(records(2))
        reports[0]["summary"].update(isolationPasses=False, budgetPasses=False)
        VERIFY(log(reports), "Release", True, 16)
        reports[0]["summary"]["outcomeFailures"] = 1
        with self.assertRaises(ValueError):
            VERIFY(log(reports), "Release", True, 16)
