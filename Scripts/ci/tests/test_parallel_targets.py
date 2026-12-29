"""The two-lane entry points must run the same checks as the ordinary targets."""
import os
from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[3]


class ParallelTargetTests(unittest.TestCase):
    def plan(self, *args, check=True):
        # GNU make follows recursive $(MAKE) lines even on a dry run. Keep the
        # environment of an outer make from silently supplying the job count.
        env = {key: value for key, value in os.environ.items()
               if key not in {"MAKEFLAGS", "MFLAGS", "MAKEOVERRIDES", "TEST_PACKAGES_JOBS",
                              "SHARED_PACKAGE_BUILD"}}
        return subprocess.run(
            ["make", "--no-print-directory", "-n", *args], env=env, cwd=ROOT,
            capture_output=True, text=True, check=check,
        )

    def test_only_the_number_of_simultaneous_test_lanes_changes(self):
        for target in ("test", "test-packages"):
            for shared in ("0", "1"):
                with self.subTest(target=target, shared=shared):
                    build = f"SHARED_PACKAGE_BUILD={shared}"
                    original = self.plan(target, build).stdout
                    parallel = self.plan(target + "-parallel", build).stdout
                    lane = "Scripts/run-test-lanes.py --jobs 1 test-packages-lane-"
                    self.assertEqual(original.count(lane), 1)
                    expected = original.replace(
                        lane, "Scripts/run-test-lanes.py --jobs 2 test-packages-lane-"
                    )
                    self.assertEqual(parallel, expected)

    def test_command_line_job_count_wins_even_in_the_recursive_make(self):
        original = self.plan("test", "TEST_PACKAGES_JOBS=3").stdout
        self.assertIn("--jobs 3 test-packages-lane-", original)
        self.assertEqual(self.plan("test-parallel", "TEST_PACKAGES_JOBS=3").stdout, original)

    def test_missing_package_still_stops_before_compilation(self):
        for target in ("test-parallel", "test-packages-parallel"):
            with self.subTest(target=target):
                result = self.plan(target, "TEST_LANE_preview=", check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("TEST_LANE_* must name package-test-<package>", result.stderr)
                self.assertNotIn("package-build-", result.stdout)


if __name__ == "__main__":
    unittest.main()
