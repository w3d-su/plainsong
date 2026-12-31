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
        for target in ("test-plan", "test-changed", "test-watch", "test-fast", "test-method", "verify"):
            self.assertRegex(makefile, rf"(?m)^{re.escape(target)}:")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) diff-check$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test-ci-tooling$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test-ios-tooling$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test-preview-typecheck$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) lint$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) check-preview-bundle$")
        self.assertRegex(makefile, r"(?m)^\s*\+\$\(MAKE\) test$")
        self.assertRegex(makefile, r"(?m)^test-hosted: test-hosted-local-env generate$")
        self.assertIn("unset XCODE_TEST_PHASE for local test-hosted", makefile)
        self.assertIn("unset XCODE_SKIP_TESTS for local test-hosted", makefile)
        self.assertIn("unset inherited XCODE_TEST_TARGETS for local test-hosted", makefile)
        self.assertIn("unset XCODE_TEST_TARGETS for hosted build", makefile)
        self.assertIn("Scripts/check-diff-whitespace.py", makefile)

    def test_verify_runs_cheap_checks_before_the_full_suite(self):
        makefile = (ROOT / "Makefile").read_text()
        body = makefile.split("verify:\n", 1)[1].split("\n\n", 1)[0]
        patterns = ("$(MAKE) diff-check", "$(MAKE) test-ci-tooling", "$(MAKE) test-ios-tooling",
                    "$(MAKE) test-preview-typecheck", "$(MAKE) lint", "$(MAKE) check-preview-bundle")
        order = [body.index(pattern) for pattern in patterns] + [body.rindex("$(MAKE) test")]
        self.assertEqual(order, sorted(order))

    def test_hosted_targets_enable_incremental_project_generation(self):
        makefile = (ROOT / "Makefile").read_text()
        for target in ("test-hosted", "test-hosted-build"):
            self.assertRegex(makefile, rf"(?m)^{re.escape(target)}: export PLAINSONG_INCREMENTAL_PROJECT = 1$")

    def test_fast_method_entry_point_forwards_the_exact_xctest_identifier(self):
        makefile = (ROOT / "Makefile").read_text()
        self.assertIn('test-hosted XCODE_TEST_TARGETS="$(TEST_METHOD)"', makefile)
        self.assertIn("Bundle/Class/testMethod", makefile)
        self.assertIn("PlainsongUITests/*", makefile)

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
        self.assertTrue(steps[0].xctests)
        self.assertTrue(all(
            selector.startswith("PlainsongTests/EditorFindHostedGateTests/")
            for selector in steps[0].xctests
        ))

    def test_shared_hosted_helper_without_test_methods_stays_conservative(self):
        steps = local_test_plan.plan([
            "AppTests/EditorReplaceUIHostedTestSupport.swift",
        ])
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].xctests, ("PlainsongTests",))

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

    def test_diff_checker_changes_select_ci_tooling(self):
        steps = local_test_plan.plan(["Scripts/check-diff-whitespace.py"])
        self.assertEqual([step.command for step in steps], [("make", "test-ci-tooling")])


if __name__ == "__main__":
    unittest.main()
