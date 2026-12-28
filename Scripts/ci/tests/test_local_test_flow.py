"""Regression checks for the small local-test entry points."""

import re
import sys
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts"))
import local_test_plan


class LocalTestFlowTests(unittest.TestCase):
    def test_makefile_exposes_the_three_local_entry_points_and_review_gate(self):
        makefile = (ROOT / "Makefile").read_text()
        for target in ("test-plan", "test-changed", "test-watch", "verify"):
            self.assertRegex(makefile, rf"(?m)^{re.escape(target)}:")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) lint$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test-ios-tooling$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test-preview-typecheck$")

    def test_package_source_selects_build_then_filtered_package_tests(self):
        steps = local_test_plan.plan([
            "Packages/MarkdownCore/Sources/MarkdownCore/DocumentSession.swift",
        ])
        self.assertEqual(len(steps), 2)
        build, test = steps
        self.assertEqual(build.command, ("swift", "build", "--build-tests"))
        self.assertEqual(test.command, ("swift", "test", "--skip-build"))
        self.assertEqual(test.xctests, ("MarkdownCoreTests",))

    def test_test_file_selection_keeps_hosted_run_narrow(self):
        steps = local_test_plan.plan([
            "AppTests/EditorFindHostedGateTests.swift",
        ])
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].command[:2], ("make", "test-hosted"))
        self.assertEqual(steps[0].xctests, ("PlainsongTests/EditorFindHostedGateTests",))

    def test_preview_test_selection_avoids_a_full_preview_run(self):
        steps = local_test_plan.plan(["preview-src/test/asset-path.test.ts"])
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].command[:2], ("./node_modules/.bin/vitest", "run"))
        self.assertEqual(steps[0].command[2:], ("test/asset-path.test.ts",))

    def test_ios_source_remains_an_explicit_manual_gate(self):
        steps = local_test_plan.plan(["AppIOS/App/IOSProductionRootView.swift"])
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].command, ("make", "ios-test"))
        self.assertTrue(steps[0].manual)
        self.assertTrue(steps[0].simulator)

    def test_shared_inputs_fall_back_to_the_full_mac_suite(self):
        steps = local_test_plan.plan(["project.yml"])
        self.assertEqual([step.command for step in steps], [("make", "test")])
        self.assertTrue(steps[0].manual)


if __name__ == "__main__":
    unittest.main()
