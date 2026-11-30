#!/usr/bin/env python3
"""Regression coverage for run-test-lanes.py, which `make test-packages` runs through."""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

RUNNER = Path(__file__).with_name("run-test-lanes.py")
REPOSITORY_MAKEFILE = RUNNER.resolve().parent.parent / "Makefile"


class RunTestLanesTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="plainsong-test-lanes-tests.")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        shutil.copytree(RUNNER.with_name("test-lane-fixtures"), self.directory, dirs_exist_ok=True)

    def environment(self, github=False, stop_grace=None):
        # The fixture's make must not inherit the flags or GitHub mode of the make or
        # workflow that runs these tests.
        environment = {
            name: value
            for name, value in os.environ.items()
            if name not in ("MAKEFLAGS", "MFLAGS", "MAKELEVEL", "GITHUB_ACTIONS", "PLAINSONG_TEST_LANES_STOP_GRACE_SECONDS")
        }
        if github:
            environment["GITHUB_ACTIONS"] = "true"
        if stop_grace is not None:
            environment["PLAINSONG_TEST_LANES_STOP_GRACE_SECONDS"] = str(stop_grace)
        environment["PYTHON"] = sys.executable
        return environment

    def command(self, jobs, lanes):
        return [sys.executable, str(RUNNER), "--directory", str(self.directory), "--jobs", str(jobs), *lanes]

    def start_runner(self, jobs, *lanes, stop_grace=None, stderr=subprocess.STDOUT):
        runner = subprocess.Popen(
            self.command(jobs, lanes),
            env=self.environment(stop_grace=stop_grace),
            stdout=subprocess.PIPE,
            stderr=stderr,
            text=True,
        )
        self.addCleanup(runner.stdout.close)
        self.addCleanup(runner.kill)
        return runner

    def run_lanes(self, jobs, *lanes, github=False):
        return subprocess.run(
            self.command(jobs, lanes),
            env=self.environment(github),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=120,
        )

    def test_one_job_runs_lanes_in_order_and_stops_at_the_first_failure(self):
        result = self.run_lanes(1, "print-a", "fail-b", "print-c")

        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertLess(result.stdout.index("a second"), result.stdout.index("b before failing"))
        self.assertIn("==> fail-b: FAILED (exit 2); the 1 after it did not run", result.stdout)
        self.assertNotIn("c first", result.stdout)

    def test_one_job_passes_when_every_lane_passes(self):
        result = self.run_lanes(1, "print-a", "print-b")

        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("==> lane 2 of 2: print-b", result.stdout)
        self.assertIn("b second", result.stdout)

    def test_several_jobs_run_lanes_at_the_same_time(self):
        result = self.run_lanes(2, "meet-a.b", "meet-b.a")

        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("a met b", result.stdout)
        self.assertIn("b met a", result.stdout)
        self.assertIn("==> 2 lanes, up to 2 at once", result.stdout)

    def test_each_log_is_printed_whole(self):
        result = self.run_lanes(2, "chatter-a.b", "chatter-b.a")

        self.assertEqual(result.returncode, 0, result.stdout)
        lines = result.stdout.splitlines()
        for lane, name in (("chatter-a.b", "a"), ("chatter-b.a", "b")):
            first = next(index for index, line in enumerate(lines) if line.startswith(f"----- {lane}: passed"))
            last = lines.index(f"----- end of {lane} -----")
            self.assertEqual(lines[first + 1:last], [f"{name} {line}" for line in range(1, 301)])

    def test_a_failure_lets_the_other_lanes_finish_and_prints_its_log_last(self):
        result = self.run_lanes(3, "print-a", "fail-b", "print-c")

        self.assertEqual(result.returncode, 1, result.stdout)
        output = result.stdout
        self.assertIn("==> fail-b: FAILED (exit 2) after", output)
        failed_log = output.index("----- fail-b: FAILED (exit 2) after")
        self.assertLess(output.index("----- end of print-a -----"), failed_log)
        self.assertLess(output.index("----- end of print-c -----"), failed_log)
        self.assertLess(failed_log, output.index("b before failing"))
        self.assertEqual(output.count("b before failing"), 1)
        self.assertIn("==> 3 lanes, up to 3 at once", output)
        self.assertIn("2 passed, 1 FAILED", output)
        self.assertNotIn("::", output)

    def test_no_more_lanes_run_at_once_than_jobs(self):
        result = self.run_lanes(2, "count-a", "count-b", "count-c", "count-d", "count-e")

        self.assertEqual(result.returncode, 0, result.stdout)
        events = (self.directory / "events").read_text().split()
        self.assertEqual(sorted(events), ["end"] * 5 + ["start"] * 5)
        running = 0
        for event in events:
            running += 1 if event == "start" else -1
            self.assertLessEqual(running, 2, events)

    def test_a_log_without_a_final_newline_does_not_swallow_the_footer(self):
        result = self.run_lanes(2, "unterminated-a", "print-b")

        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("a has no final newline\n----- end of unterminated-a -----\n", result.stdout)

    def test_github_folds_passed_logs_and_annotates_failures(self):
        result = self.run_lanes(2, "print-a", "fail-b", github=True)

        self.assertEqual(result.returncode, 1, result.stdout)
        output = result.stdout
        self.assertRegex(output, r"::group::print-a: passed in \d+ s\na first\na second\n::endgroup::\n")
        self.assertRegex(output, r"::error title=fail-b failed::FAILED \(exit 2\) after \d+ s\.")
        self.assertRegex(output, r"----- fail-b: FAILED \(exit 2\) after \d+ s -----\nb before failing\n")
        self.assertNotIn("::group::fail-b", output)

    def test_an_interrupt_stops_running_lanes_and_what_they_started(self):
        runner = self.start_runner(2, "hang-a", "print-b")
        sleeper = self.wait_for_sleeper()

        runner.send_signal(signal.SIGTERM)
        output, _ = runner.communicate(timeout=30)

        self.assertEqual(runner.returncode, 128 + signal.SIGTERM, output)
        self.assertIn("==> SIGTERM: stopping the running lanes", output)
        self.assertIn("----- hang-a: did not finish", output)
        self.assertIn("a hanging", output)
        self.assert_stopped(sleeper)

    def test_sigint_stops_child_in_its_own_process_group(self):
        runner = self.start_runner(2, "newpg-hang-a", "print-b")
        sleeper = self.wait_for_sleeper()
        self.addCleanup(self.kill_quietly, sleeper)

        runner.send_signal(signal.SIGINT)
        output, _ = runner.communicate(timeout=30)

        self.assertEqual(runner.returncode, 128 + signal.SIGINT, output)
        self.assertIn("==> SIGINT: stopping the running lanes", output)
        self.assertIn("----- newpg-hang-a: did not finish", output)
        self.assertIn("a newpg", output)
        self.assert_stopped(sleeper)

    def test_sighup_escalates_to_sigkill_when_session_child_ignores_term(self):
        runner = self.start_runner(2, "stubborn-hang-a", "print-b", stop_grace=0.2)
        sleeper = self.wait_for_sleeper()
        self.addCleanup(self.kill_quietly, sleeper)

        runner.send_signal(signal.SIGHUP)
        output, _ = runner.communicate(timeout=30)

        self.assertEqual(runner.returncode, 128 + signal.SIGHUP, output)
        self.assertIn("==> SIGHUP: stopping the running lanes", output)
        self.assertIn("----- stubborn-hang-a: did not finish", output)
        self.assertIn("a stubborn", output)
        self.assert_stopped(sleeper)

    def test_interrupt_prints_logs_of_already_failed_and_running_lanes(self):
        runner = self.start_runner(2, "fail-a", "hang-b", "newpg-hang-c", "print-d")
        prefix = []
        seen_failure = False
        while True:
            line = runner.stdout.readline()
            if not line:
                break
            prefix.append(line)
            if "==> fail-a: FAILED" in line:
                seen_failure = True
                break
        self.assertTrue(seen_failure, "".join(prefix))
        sleeper_b = self.wait_for_sleeper("b")
        sleeper_c = self.wait_for_sleeper("c")
        self.addCleanup(self.kill_quietly, sleeper_b)
        self.addCleanup(self.kill_quietly, sleeper_c)

        runner.send_signal(signal.SIGINT)
        rest, _ = runner.communicate(timeout=30)
        output = "".join(prefix) + rest

        self.assertEqual(runner.returncode, 128 + signal.SIGINT, output)
        self.assertIn("----- fail-a: FAILED (exit 2) after", output)
        self.assertIn("a before failing", output)
        self.assertIn("----- hang-b: did not finish", output)
        self.assertIn("b hanging", output)
        self.assertIn("----- newpg-hang-c: did not finish", output)
        self.assertIn("c newpg", output)
        self.assertNotIn("----- print-d:", output)

    def test_one_job_passes_a_stop_signal_on_and_runs_nothing_more(self):
        runner = self.start_runner(1, "hang-a", "print-b")
        sleeper = self.wait_for_sleeper()
        self.addCleanup(self.kill_quietly, sleeper)

        runner.send_signal(signal.SIGTERM)
        output, _ = runner.communicate(timeout=30)

        self.assertEqual(runner.returncode, 128 + signal.SIGTERM, output)
        self.assertNotIn("b first", output)
        self.assert_stopped(sleeper)

    def test_one_job_interrupts_recipe_before_its_final_write(self):
        runner = self.start_runner(1, "late-write-a", "print-b")
        recipe = self.wait_for_sleeper()
        self.addCleanup(self.kill_quietly, recipe)

        runner.send_signal(signal.SIGINT)
        output, _ = runner.communicate(timeout=10)

        self.assertEqual(runner.returncode, 130, output)
        self.assertFalse((self.directory / "finished-a").exists())
        self.assertNotIn("b first", output)
        self.assert_stopped(recipe)

    def test_closed_output_stops_the_other_running_lane(self):
        runner = self.start_runner(2, "stubborn-hang-a", "meet-b.release", "print-c", stop_grace=0.2, stderr=subprocess.DEVNULL)
        sleeper = self.wait_for_sleeper()
        self.addCleanup(self.kill_quietly, sleeper)
        make_pid = os.getsid(sleeper)
        self.wait_for_file("started-b")

        runner.stdout.close()
        (self.directory / "started-release").touch()
        self.assertNotEqual(runner.wait(timeout=10), 0)
        self.assert_stopped(make_pid)
        self.assert_stopped(sleeper)

    def test_session_child_finishes_cleanup_after_make_exits(self):
        for jobs in (1, 2):
            with self.subTest(jobs=jobs):
                runner = self.start_runner(jobs, f"cleanup-{jobs}", stop_grace=2)
                child = self.wait_for_sleeper(str(jobs))
                self.addCleanup(self.kill_quietly, child)
                runner.send_signal(signal.SIGINT)
                output, _ = runner.communicate(timeout=10)

                self.assertEqual(runner.returncode, 130, output)
                self.assertNotIn("cleanup incomplete", output)
                self.assertTrue((self.directory / f"cleaning-{jobs}").exists(), output)
                self.assertTrue((self.directory / f"cleaned-{jobs}").exists(), output)
                self.assert_stopped(child)

    def test_group_created_during_grace_receives_term_once_and_finishes(self):
        for jobs in (1, 2):
            with self.subTest(jobs=jobs):
                runner = self.start_runner(jobs, f"late-group-{jobs}", stop_grace=3)
                parent = self.wait_for_sleeper(str(jobs))
                self.addCleanup(self.kill_quietly, parent)
                runner.send_signal(signal.SIGINT)
                child = int(self.wait_for_file(f"spawned-{jobs}.pid").read_text())
                self.addCleanup(self.kill_quietly, child)
                output, _ = runner.communicate(timeout=10)

                self.assertEqual(runner.returncode, 130, output)
                self.assertTrue((self.directory / f"cleaned-{jobs}-late").exists(), output)
                received = (self.directory / f"cleaning-{jobs}-late").read_text().splitlines()
                self.assertEqual(received, ["SIGTERM"])
                self.assert_stopped(child)

    def test_unavailable_ps_reports_incomplete_cleanup_on_stderr(self):
        (self.directory / "make").symlink_to(shutil.which("make"))
        ps = self.directory / "ps"
        ps.write_text("#!/bin/sh\nexit 1\n")
        with patch.dict(os.environ, PATH=str(self.directory)):
            for mode in (0o644, 0o755):
                ps.chmod(mode)
                for jobs in (1, 2):
                    with self.subTest(mode=mode, jobs=jobs):
                        name = f"{mode}-{jobs}"
                        runner = self.start_runner(jobs, f"cleanup-{name}", stop_grace=0.2, stderr=subprocess.PIPE)
                        child = self.wait_for_sleeper(name)
                        session = os.getsid(child)
                        try:
                            runner.send_signal(signal.SIGINT)
                            output, errors = runner.communicate(timeout=10)
                        finally:
                            self.kill_quietly(child)
                        self.assertEqual(runner.returncode, 130, output)
                        self.assertIn("cleanup incomplete", errors)
                        self.assertIn(str(session), errors)
                        self.assertIn("ps", errors)
                        self.assert_stopped(session)

    def test_ps_failing_after_discovery_still_stops_known_groups(self):
        ps = self.directory / "ps"
        ps.write_text(
            f"#!{sys.executable}\n"
            "import os, sys\n"
            "from pathlib import Path\n"
            "listing = Path(__file__).with_name('sleeper-known.pid')\n"
            "if not listing.exists(): sys.exit(1)\n"
            "print(os.getppid(), listing.read_text())\n"
            "listing.rename(listing.with_suffix('.listed'))\n"
        )
        ps.chmod(0o755)
        with patch.dict(os.environ, PATH=f"{self.directory}{os.pathsep}{os.environ['PATH']}"):
            runner = self.start_runner(2, "stubborn-hang-known", stop_grace=0.2)
            child = self.wait_for_sleeper("known")
            self.addCleanup(self.kill_quietly, child)
            runner.send_signal(signal.SIGINT)
            output, _ = runner.communicate(timeout=10)

        self.assertEqual(runner.returncode, 130, output)
        self.assertIn("cleanup incomplete", output)
        self.assert_stopped(child)

    def assert_stopped(self, pid):
        deadline = time.monotonic() + 10
        while self.is_running(pid) and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertFalse(self.is_running(pid), f"process {pid} survived the runner")

    def wait_for_file(self, name):
        path = self.directory / name
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and not path.exists():
            time.sleep(0.02)
        self.assertTrue(path.exists(), f"timed out waiting for {name}")
        return path

    def wait_for_sleeper(self, name="a"):
        return int(self.wait_for_file(f"sleeper-{name}.pid").read_text())

    @staticmethod
    def kill_quietly(pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    @staticmethod
    def is_running(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def test_jobs_must_be_positive(self):
        result = self.run_lanes(0, "print-a")

        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertNotIn("a first", result.stdout)

    def test_a_lane_killed_by_a_signal_with_several_jobs_lets_other_lanes_finish(self):
        result = self.run_lanes(2, "signal-lane-a", "print-b")

        self.assertEqual(result.returncode, 1, result.stdout)
        output = result.stdout
        self.assertIn("==> signal-lane-a: FAILED (signal 9) after", output)
        self.assertIn("----- signal-lane-a: FAILED (signal 9) after", output)
        self.assertIn("a before signal", output)
        self.assertIn("b second", output)
        self.assertIn("1 passed, 1 FAILED", output)

    def dry_run(self, target, *overrides):
        return subprocess.run(
            ["make", "-n", "-f", str(REPOSITORY_MAKEFILE), target, *overrides],
            cwd=REPOSITORY_MAKEFILE.parent,
            env=self.environment(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=30,
        )

    def test_portable_core_accepts_one_package_independently_of_lanes(self):
        result = self.dry_run("test-portable-core", "PORTABLE_PACKAGES=WorkspaceCore")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("for pkg in WorkspaceCore;", result.stdout)

    def test_makefile_lane_checks_reject_missing_or_duplicate_steps(self):
        ok = self.dry_run("test-packages")
        self.assertEqual(ok.returncode, 0, ok.stdout)

        missing_package = self.dry_run("test-packages", "TEST_LANE_preview=")
        self.assertNotEqual(missing_package.returncode, 0, missing_package.stdout)
        self.assertIn("TEST_LANE_* must name package-test-<package> for each of:", missing_package.stdout)

        duplicate_package = self.dry_run("test-packages", "TEST_LANE_preview=package-test-PreviewKit package-test-EditorKit")
        self.assertNotEqual(duplicate_package.returncode, 0, duplicate_package.stdout)
        self.assertIn("A package is in two test lanes:", duplicate_package.stdout)

        missing_tooling = self.dry_run("test-packages", "TEST_LANE_editor=package-test-EditorKit")
        self.assertNotEqual(missing_tooling.returncode, 0, missing_tooling.stdout)
        self.assertIn("TEST_LANE_* must include test-packages-tooling exactly once.", missing_tooling.stdout)

        duplicate_tooling = self.dry_run("test-packages", "TEST_LANE_preview=package-test-PreviewKit test-packages-tooling")
        self.assertNotEqual(duplicate_tooling.returncode, 0, duplicate_tooling.stdout)
        self.assertIn("TEST_LANE_* must include test-packages-tooling exactly once.", duplicate_tooling.stdout)

        aggregate = self.dry_run("test", "TEST_LANE_preview=")
        self.assertNotEqual(aggregate.returncode, 0, aggregate.stdout)
        self.assertIn("TEST_LANE_* must name package-test-<package> for each of:", aggregate.stdout)


if __name__ == "__main__":
    unittest.main()
