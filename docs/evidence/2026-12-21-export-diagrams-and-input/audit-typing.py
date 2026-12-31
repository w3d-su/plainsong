"""Replay the unchanged E9 comparisons and verify the new cancellation keys separately."""

from copy import deepcopy
import gzip
import hashlib
import json
from pathlib import Path
import runpy
import sys


HERE = Path(__file__).resolve().parent
BASE = runpy.run_path(str(HERE.parent / "2026-12-20-export-render-and-typing" / "audit-typing.py"))
PREFIX = BASE["PREFIX"]


def tail(record, first):
    # The recorded Release workload requires 16 cancellations. Preserve every pair
    # when computing the bootstrap over rounds, regardless of completion time.
    controls, after = [], []
    for row in record["rounds"]:
        assert row["outcome"] == "cancelledWithoutWriting"
        assert row["exportArm"][0]["exportActiveAtStart"]
        for source, dest in (("exportArm", after), ("withoutExport", controls)):
            keys = row[source][1:4]
            assert [k["position"] for k in keys] == [1, 2, 3]
            dest.append([k["handlerMilliseconds"] for k in keys])
    assert len(controls) == len(after) == 16
    comparison = record["summary"]["comparisons"][1]
    assert comparison["stratum"] == "afterCancellationKey"
    a = BASE["distribution"](sum(controls, []))
    b = BASE["distribution"](sum(after, []))
    diff = BASE["interval"](controls, after)
    for field, expected in (("withoutExport", a), ("duringExport", b), ("medianDifference", diff)):
        BASE["check_numbers"](expected, comparison[field])
    assert comparison["covered"] and comparison["roundsWithDuringSamples"] == 16
    within = diff["upper"] <= 1
    share = b["overBudgetShare"] <= a["overBudgetShare"] + 0.01
    assert comparison["isolationPasses"] == within and comparison["shareWithinMargin"] == share
    first["gates"][1] &= within
    first["gates"][2] &= share and b["p95"] < 16
    first["strata"].append(dict(name=comparison["stratum"], control=a, export=b, difference=diff,
                                 coverage=True, sharePass=share))


def audit(data):
    if not __debug__:
        raise ValueError("All assertions must be enabled")
    results = {}
    for line in data.splitlines():
        if not line.startswith(PREFIX):
            continue
        record = json.loads(line[len(PREFIX):])
        summary = record["summary"]
        key = summary["scenario"] + "." + summary["product"]
        assert key not in results
        if summary["scenario"] == "sameDocument":
            assert len(summary["comparisons"]) == 2
            original = deepcopy(record)
            s = original["summary"]
            s["comparisons"].pop()
            head = s["comparisons"][0]
            s["isolationPasses"] = head["isolationPasses"]
            s["budgetPasses"] = (s["firstKeystrokeDuringExport"]["count"] > 0
                                 and s["firstKeystrokeDuringExport"]["p95"] < 16
                                 and head["covered"] and head["shareWithinMargin"])
            results[key] = BASE["check_report"](original)
            tail(record, results[key])
        else:
            results[key] = BASE["check_report"](record)
        assert results[key]["gates"] == [summary[g] for g in BASE["GATES"]]
    assert set(results) == {s + "." + p for s in BASE["STRATA"] for p in ("html", "pdf")}
    return results


if __name__ == "__main__":
    for arg in sys.argv[1:]:
        file = Path(arg)
        raw = gzip.decompress(file.read_bytes())
        receipt = json.loads(file.with_suffix("").with_suffix(".json").read_bytes())
        result = audit(raw)
        assert hashlib.sha256(raw).hexdigest() == receipt["recordsSHA256"] and result == receipt["audit"]
        assert all(all(r["gates"]) for r in result.values()) == (receipt["exitCode"] == 0)
        for name, item in result.items():
            print(file.name, name, item["gates"])
