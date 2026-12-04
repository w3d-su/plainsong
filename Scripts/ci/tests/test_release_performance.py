import json
from pathlib import Path
import re
import sys
import unittest


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts/context-eval"))
from release_policy import compile_policy, probe


class ReleasePerformanceTests(unittest.TestCase):
    def test_incomplete_policy_cannot_close_release_gates(self):
        policy = json.loads((ROOT / "docs/release-performance.json").read_bytes())
        for missing in ({"typing": policy["typing"]},
                        {**policy, "typing": {key: value for key, value in policy["typing"].items() if key != "where"}}):
            with self.subTest(metrics=list(missing)), self.assertRaises(ValueError):
                compile_policy(missing)

    def test_published_release_contract(self):
        policy = compile_policy(json.loads((ROOT / "docs/release-performance.json").read_bytes()))
        checks, observations = probe(policy)
        for name, points in checks.items():
            with self.subTest(metric=name):
                self.assertEqual(points, [1, 1], observations[name])
        document = (ROOT / "docs/release-performance.md").read_text()
        rows = re.findall(r"^\| (\w+) \| [^\n]* \| (\d+) (ms|MB) \|$", document, re.M)
        self.assertEqual({name.lower(): (int(limit), unit) for name, limit, unit in rows},
                         {name: (rule["limit"], "MB" if name == "memory" else "ms") for name, rule in policy.items()})
