"""Selection and execution safeguards for the opt-in local edit loop."""
from contextlib import contextmanager, redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Event
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts"))
import local_test_plan as planner
import local_tests as runner


PACKAGE_TEST = "Packages/MarkdownCore/Tests/MarkdownCoreTests/MarkdownEditingTests.swift"
SOURCE = "Packages/MarkdownCore/Sources/MarkdownCore/ListEditing.swift"
PREVIEW_TEST = "preview-src/test/asset-path.test.ts"
HOSTED_TEST = "AppTests/AppAppearanceTests.swift"


class SelectionTests(unittest.TestCase):
    def test_every_mac_package_builds_before_it_tests(self):
        makefile = (ROOT / "Makefile").read_text().splitlines()
        packages = {word for line in makefile if line.startswith(("PACKAGES :=", "PORTABLE_PACKAGES :="))
                    for word in line.split()[2:]}
        self.assertEqual(set(planner.PACKAGES), packages)
        for name in packages:
            build, test = planner.plan([f"Packages/{name}/Sources/File.swift"])
            self.assertEqual(build.directory, f"Packages/{name}")
            self.assertEqual(build.directory, test.directory)
            self.assertEqual(build.command, ("swift", "build", "--build-tests"))
            self.assertEqual(test.command, ("swift", "test", "--skip-build"))
            self.assertEqual(test.xctests, (name + "Tests",))
            self.assertTrue(build.native and test.native)

    def test_multiple_classes_and_extensions_come_from_contents(self):
        _, swift, hosted = planner.plan([PACKAGE_TEST, "AppTests/GlassThemeHostedTests.swift"])
        self.assertEqual(swift.xctests, ("MarkdownCoreTests/MarkdownEditCommandTests",
                                         "MarkdownCoreTests/MarkdownEditingTests",
                                         "MarkdownCoreTests/PreviewCheckboxRangeTests"))
        self.assertEqual(swift.command[-1],
                         r"^MarkdownCoreTests\.(MarkdownEditCommandTests|MarkdownEditingTests|PreviewCheckboxRangeTests)/")
        self.assertEqual(hosted.xctests, ("PlainsongTests/EditorFindHostedGateTests",
                                          "PlainsongTests/GlassThemePreferencesTests"))
        self.assertEqual(hosted.command[-1], "XCODE_TEST_TARGETS=" + " ".join(hosted.xctests))
        self.assertIn("PLAINSONG_INCREMENTAL_PROJECT=1", hosted.command)

    def test_source_helper_or_deleted_file_widens_only_its_suite(self):
        for path in (SOURCE, "Packages/MarkdownCore/Tests/MarkdownCoreTests/TextSearchTestSupport.swift",
                     "Packages/MarkdownCore/Tests/MarkdownCoreTests/RemovedTests.swift"):
            with self.subTest(path=path):
                _, swift, hosted = planner.plan([path, PACKAGE_TEST, HOSTED_TEST])
                self.assertNotIn("--filter", swift.command)
                self.assertEqual(hosted.xctests, ("PlainsongTests/AppAppearanceTests",))
        hosted, = planner.plan(["App/Document.swift", HOSTED_TEST, "PerformanceTests/Support.swift"])
        self.assertEqual(hosted.xctests, ("PerformanceTests", "PlainsongTests"))

    def test_hosted_entries_are_deduplicated(self):
        hosted, = planner.plan(["AppTests/ExportHTMLCommandAppTests+Matrix.swift",
                                "AppTests/ExportHTMLCommandAppTests+Isolation.swift", HOSTED_TEST])
        self.assertEqual(hosted.xctests, ("PlainsongTests/AppAppearanceTests",
                                          "PlainsongTests/ExportHTMLCommandAppTests"))

    def test_conditional_compilation_does_not_hide_indented_test_classes(self):
        hosted, = planner.plan(["AppTests/DebugEditorFindFixtureQuarantineRaceTests.swift", "project-reference.md"])
        self.assertEqual(hosted.xctests, ("PlainsongTests/EditorFindQuarantineLiveRaceTests",
                                          "PlainsongTests/EditorFindQuarantineStaleRaceTests"))

    def test_preview_test_files_can_be_focused_but_support_and_sources_widen(self):
        focused, = planner.plan([PREVIEW_TEST, "README.md"])
        self.assertEqual(focused.command[2:], ("test/asset-path.test.ts",))
        for path in ("preview-src/test/removed.test.ts", "preview-src/test/segmented-render-helpers.ts",
                     "App/Resources/preview/bundle.js"):
            preview, = planner.plan([PREVIEW_TEST, path])
            self.assertEqual(preview.command, focused.command[:2])
        check, all_tests = planner.plan(["preview-src/src/asset-path.ts", PREVIEW_TEST])
        self.assertEqual(check.command, ("npm", "run", "typecheck"))
        self.assertEqual(all_tests.command, focused.command[:2])

    def test_bridge_reaches_both_sides(self):
        preview, build, test = planner.plan(planner.BRIDGE)
        self.assertEqual(preview.directory, "preview-src")
        self.assertEqual(build.directory, "Packages/PreviewKit")
        self.assertEqual(test.xctests, ("PreviewKitTests",))
        check, *mirrored = planner.plan(["preview-src/src/bridge.ts"])
        self.assertEqual(check.command, ("npm", "run", "typecheck"))
        self.assertEqual(mirrored, [preview, build, test])

    def test_unknown_and_shared_changes_expand_to_full_suite_only_once(self):
        self.assertEqual(planner.plan([]), [])
        self.assertEqual(planner.plan(["README.md", "docs/guide.md"]), [])
        for name in ("project.yml", "agent.md", "Fixtures/sample.md", "docs/evidence/test.md",
                     "Packages/NewPackage/Test.swift", "unexpected"):
            full, = planner.plan([name, SOURCE, HOSTED_TEST, PREVIEW_TEST])
            self.assertEqual(full.command, ("make", "test"))
            self.assertTrue(full.manual and full.native)

    def test_ios_targets_retain_their_own_lock_and_require_manual_execution(self):
        steps = planner.plan(["AppIOS/App/PlainsongIOSApp.swift", "Packages/EditorKitIOS/Sources/X.swift",
                              "IOSAcceptanceTests/UI/New.swift", "Scripts/ios/PreviewTestHost/App.swift"])
        self.assertEqual([s.command[1] for s in steps], ["ios-acceptance", "ios-preview", "ios-test"])
        self.assertTrue(all(step.manual and not step.native for step in steps))
        for step in steps:
            with patch.dict(os.environ, IOS_DESTINATION=""), self.assertRaisesRegex(ValueError, "IOS_DESTINATION"):
                runner.execute(step)

    def test_acceptance_components_use_the_mac_harness_without_a_destination(self):
        paths = ["IOSAcceptanceTests/" + relative for relative in (
            "Package.swift", "Package.resolved", "Sources/IOSAcceptanceHarness/AuthoringAcceptance.swift",
            "Tests/IOSAcceptanceHarnessTests/BehaviorTests.swift", "Resources/example.md")]
        for path in paths:
            with self.subTest(path=path):
                component, = planner.plan([path])
                self.assertEqual(component.command, ("make", "ios-acceptance-components"))
                self.assertFalse(component.native or component.manual)
        with patch.dict(os.environ, IOS_DESTINATION=""), patch.object(runner.subprocess, "run") as invoke:
            runner.execute(component)
            invoke.assert_called_once_with(component.command, cwd=ROOT, check=True)
        for watching in (True, False):
            mixed = planner.plan(paths + ["IOSAcceptanceTests/UI/New.swift"], watching=watching)
            self.assertEqual([s.command[1] for s in mixed], ["ios-acceptance-components", "ios-acceptance"])
            self.assertEqual([s.manual for s in mixed], [False, True])

    def test_script_changes_select_their_tooling_suites(self):
        steps = planner.plan(["Scripts/local_tests.py", "Scripts/ci/tests/test_local_tests.py", "Scripts/ios/c0.sh"])
        self.assertEqual([s.command for s in steps], [("make", "test-ci-tooling"), ("make", "test-ios-tooling")])
        self.assertEqual([s.command for s in planner.plan(["Makefile"])], [("make", "test-ci-tooling"),
                                                                           ("make", "test")])

    def test_makefile_guards_local_hosted_environment_and_exposes_diff_check(self):
        makefile = (ROOT / "Makefile").read_text()
        self.assertIn("test-hosted-local-env", makefile)
        self.assertIn("unset inherited XCODE_TEST_TARGETS for local test-hosted", makefile)
        self.assertIn("Scripts/check-diff-whitespace.py", makefile)


class GitChangesTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for module in (planner, runner):
            root = patch.object(module, "ROOT", self.root)
            root.start()
            self.addCleanup(root.stop)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        for path in ("staged", "dirty", "deleted", "old", ".gitignore"):
            (self.root / path).write_text("ignored\n")
        self.git("add", ".")
        self.git("commit", "-qm", "base")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root)

    def test_all_working_changes_including_both_sides_of_moves(self):
        self.assertEqual(planner.working_changes(), set())
        (self.root / "staged").write_text("edit")
        self.git("add", "staged")
        (self.root / "dirty").write_text("unstaged")
        (self.root / "deleted").unlink()
        self.git("mv", "old", "new")
        (self.root / "folder").mkdir()
        (self.root / "folder/file with\na newline").touch()
        (self.root / "ignored").touch()
        self.assertEqual(planner.working_changes(),
                         {"staged", "dirty", "deleted", "old", "new", "folder/file with\na newline"})

    def test_base_excludes_changes_unique_to_upstream_and_rejects_missing_refs(self):
        self.git("branch", "base")
        self.git("checkout", "-qb", "topic")
        self.git("mv", "old", "new")
        self.git("commit", "-qm", "topic")
        self.git("checkout", "-q", "base")
        (self.root / "upstream").touch()
        self.git("add", "upstream")
        self.git("commit", "-qm", "upstream")
        self.git("checkout", "-q", "topic")
        self.assertEqual(planner.committed_changes("base"), {"old", "new"})
        with self.assertRaises(subprocess.CalledProcessError):
            planner.committed_changes("--help")

    def test_snapshot_detects_another_save_and_a_revert(self):
        path = self.root / "dirty"
        path.write_text("change")
        before = runner.snapshot()
        path.write_text("changed again")
        self.assertNotEqual(before, runner.snapshot())
        path.write_text("ignored\n")
        self.assertEqual(runner.snapshot(), {})

    def test_partial_class_recognition_and_mixed_test_styles_widen_the_suite(self):
        file = self.root / "ExampleTests.swift"
        named = "final class ExampleTests: XCTestCase { func testExample() {} }\n"
        file.write_text(named)
        self.assertEqual(planner.test_names(file.name), {"ExampleTests"})
        for extra in ("class Regression: XCTestCase { func testOther() {} }", "@Test func other() {}"):
            file.write_text(named + extra)
            self.assertEqual(planner.test_names(file.name), set())

    def test_explicit_file_overrides_diff_and_invalid_selections_do_not_execute(self):
        (self.root / "dirty").write_text("change")
        with patch.dict(os.environ, TEST_BASE="", TEST_FILE=""), patch.object(runner, "run") as run:
            with patch.object(sys, "argv", ["runner", "--plan", "--file", "old"]):
                self.assertEqual(runner.main(), 0)
            run.assert_called_once_with({"old"}, dry_run=True)
            run.reset_mock()
            for other in (["--file", "../outside"], ["--file", "unknown"], ["--base", "HEAD", "--file", "old"]):
                with patch.object(sys, "argv", ["runner", *other]), redirect_stderr(io.StringIO()), \
                        self.assertRaises(SystemExit) as result:
                    runner.main()
                self.assertNotEqual(result.exception.code, 0)
            run.assert_not_called()


class ExecutionTests(unittest.TestCase):
    def setUp(self):
        for redirect in (redirect_stdout, redirect_stderr):
            redirector = redirect(io.StringIO())
            redirector.__enter__()
            self.addCleanup(redirector.__exit__, None, None, None)

    def test_missing_skipped_or_similarly_named_xctests_never_count(self):
        def check(output):
            step = planner.Step((sys.executable, "-c", f"print({output!r})"), xctests=("One/Alpha", "Two"))
            runner.check_xctests(step, ROOT)
        alpha = "Test Case '-[One.Alpha testHit]' passed (0.1 seconds)."
        beta = "Test Case '-[Two.Beta testHit]' passed (0.1 seconds)."
        check(alpha + "\n" + beta)
        for output in ("", beta, alpha, alpha.replace("Alpha", "AlphaTwo") + beta,
                       alpha + beta.replace("passed", "skipped")):
            with self.subTest(output=output), self.assertRaisesRegex(ValueError, "No passing XCTest"):
                check(output)

    def test_bundle_level_xctest_success_satisfies_bundle_selection(self):
        class FakeProcess:
            stdout = ["Test Suite 'PlainsongTests.xctest' passed at 0.001 seconds.\n"]

            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def wait(self):
                return 0

        step = planner.Step(("make", "test-hosted"), xctests=("PlainsongTests",), native=True)
        with patch.object(runner.subprocess, "Popen", return_value=FakeProcess()):
            runner.check_xctests(step, runner.ROOT)

    def test_method_level_xctest_success_satisfies_method_selection(self):
        class FakeProcess:
            stdout = ["Test Case '-[PlainsongTests.EditorFindHostedGateTests testFinds]' passed (0.001 seconds).\n"]

            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def wait(self):
                return 0

        step = planner.Step(
            ("make", "test-hosted"),
            xctests=("PlainsongTests/EditorFindHostedGateTests/testFinds",),
            native=True,
        )
        with patch.object(runner.subprocess, "Popen", return_value=FakeProcess()):
            runner.check_xctests(step, runner.ROOT)

    def test_inherited_shard_settings_cannot_skip_rebuilding_or_shrink_full_checks(self):
        for target, option in ((HOSTED_TEST, "XCODE_TEST_PHASE"), (HOSTED_TEST, "XCODE_SKIP_TESTS"),
                               ("project.yml", "XCODE_TEST_TARGETS")):
            with self.subTest(option=option), patch.dict(os.environ, {option: "test"}, clear=True), \
                    self.assertRaisesRegex(ValueError, option):
                runner.execute(planner.plan([target])[0])

    def test_inherited_hosted_targets_are_rejected_without_an_explicit_selection(self):
        step = planner.Step(("make", "test-hosted"), xctests=("PlainsongTests",), native=True)
        with patch.dict(os.environ, {"XCODE_TEST_TARGETS": "PlainsongTests/Old"}, clear=True):
            with self.assertRaisesRegex(ValueError, "XCODE_TEST_TARGETS"):
                runner.execute(step)

    def test_inherited_hosted_environment_is_rejected_before_any_step_runs(self):
        calls = []
        steps = [
            planner.Step(("make", "test-ci-tooling")),
            planner.Step(("make", "test-hosted"), xctests=("PlainsongTests",), native=True),
        ]
        with patch.dict(os.environ, {"XCODE_TEST_PHASE": "build"}), patch.object(
            runner, "execute", side_effect=lambda step: calls.append(step)
        ):
            self.assertFalse(runner.run_steps(steps))
        self.assertEqual(calls, [])

    def test_vitest_requires_a_pass_in_each_selected_file(self):
        with tempfile.TemporaryDirectory() as directory:
            cwd = Path(directory)
            (cwd / "vitest").touch()
            step = planner.Step(("./vitest", "run", "test/a.ts", "test/b.ts"))
            results = []

            def report(command, **kwargs):
                out = Path(command[-1].partition("=")[2])
                out.write_text(json.dumps({"testResults": results}))

            with patch.object(runner.subprocess, "run", side_effect=report):
                for name, status in (("a", "passed"), ("b", "pending")):
                    results.append({"name": str(cwd / f"test/{name}.ts"), "assertionResults": [{"status": status}]})
                    with self.assertRaisesRegex(ValueError, "test/b.ts"):
                        runner.check_preview(step, cwd)
                results[1]["assertionResults"][0]["status"] = "passed"
                runner.check_preview(step, cwd)

    def test_build_failure_stops_before_skip_build_and_releases_lock(self):
        events = []

        @contextmanager
        def lock(**kwargs):
            events.append("lock")
            try:
                yield True
            finally:
                events.append("unlock")

        def execute(step):
            events.append(step.command[1])
            if fail:
                raise subprocess.CalledProcessError(1, step.command)

        with patch.object(runner, "native_lock", lock), patch.object(runner, "execute", execute):
            fail = True
            self.assertFalse(runner.run({SOURCE}))
            self.assertEqual(events, ["lock", "build", "unlock"])
            events.clear()
            fail = False
            self.assertTrue(runner.run({SOURCE}))
            self.assertEqual(events, ["lock", "build", "test", "unlock"])

    def test_no_side_effects_on_plan_and_no_ui_on_save(self):
        with patch.object(runner, "execute") as execute, patch.object(runner, "native_lock") as lock:
            runner.run({SOURCE, PREVIEW_TEST}, dry_run=True)
            for name in ("project.yml", "PlainsongUITests/EditorFindAcceptanceTests.swift", "AppIOS/Scene.swift"):
                self.assertEqual(runner.select_steps({name}, watching=True), [])
            execute.assert_not_called()
            lock.assert_not_called()

    def test_watcher_coalesces_saves_and_keeps_changes_during_a_run(self):
        snapshots = [{"A": 1}, {"A": 2}, {"A": 3, "B": 1}, {"A": 3, "B": 1}, {"B": 1}, {"B": 1}]
        with patch.object(runner, "snapshot", side_effect=snapshots), patch.object(runner.time, "sleep"), \
                patch.object(runner, "select_steps", return_value=[]) as run, self.assertRaises(StopIteration):
            runner.watch_edits({"branch"}, set())
        self.assertEqual([call.args[0] for call in run.call_args_list], [{"A", "branch"}, {"A", "B"}, {"A"}])

    def test_busy_native_lock_keeps_preview_live_and_merges_queued_edits(self):
        saves = [{PACKAGE_TEST: 1}, {PACKAGE_TEST: 1, PREVIEW_TEST: 1},
                 {PACKAGE_TEST: 1, PREVIEW_TEST: 1, SOURCE: 1}]
        states = [saves[0], saves[1], saves[1], saves[2], saves[2], saves[2]]
        turns = []
        enqueue = runner.queue_native_lock

        def reserve(foreground):
            turns.append(enqueue(foreground))
            return turns[-1]

        with tempfile.TemporaryDirectory() as directory, patch.object(runner, "LOCK", Path(directory) / "lock"), \
                patch.object(runner, "execute") as execute, patch.object(runner.time, "sleep"), \
                patch.object(runner, "wait"), patch.object(runner, "queue_native_lock", reserve):
            def snapshots():
                with runner.native_lock():
                    yield from states[:-1]
                    self.assertEqual([call.args[0].directory for call in execute.call_args_list], ["preview-src"])
                    self.assertEqual(len(turns), 1)
                turns[0].result(timeout=5)
                yield states[-1]

            with patch.object(runner, "snapshot", side_effect=snapshots()), self.assertRaises(StopIteration):
                runner.watch_edits(set(), set())
            self.assertEqual([call.args[0] for call in execute.call_args_list], planner.plan([PREVIEW_TEST, SOURCE]))

    def test_one_blocking_request_holds_the_turn_until_the_batch_exits(self):
        flock = runner.fcntl.flock
        registered = Event()

        def observe(stream, flags):
            if flags == runner.fcntl.LOCK_EX:
                registered.set()
            flock(stream, flags)

        with tempfile.TemporaryDirectory() as directory, patch.object(runner, "LOCK", Path(directory) / "lock"), \
                patch.object(runner.fcntl, "flock", side_effect=observe):
            with runner.native_lock():
                turn = runner.queue_native_lock()
                self.assertTrue(registered.wait(5))
                self.assertFalse(turn.done())
            turn.result(timeout=5)
            with runner.LOCK.open("a") as other:
                flags = runner.fcntl.LOCK_EX | runner.fcntl.LOCK_NB
                with self.assertRaises(BlockingIOError):
                    flock(other, flags)
                with patch.object(runner, "execute", side_effect=OSError("build failed")):
                    self.assertFalse(runner.run_steps(planner.plan([SOURCE]), turn=turn))
                flock(other, flags)

    def test_queued_lock_error_does_not_run_native_steps(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(runner, "LOCK", Path(directory)), \
                patch.object(runner, "execute") as execute:
            turn = runner.queue_native_lock()
            self.assertIsInstance(turn.exception(timeout=5), OSError)
            self.assertFalse(runner.run_steps(planner.plan([SOURCE]), turn=turn))
            execute.assert_not_called()

    def test_manual_changes_do_not_hide_automatic_steps_in_same_batch(self):
        edits = {HOSTED_TEST, PREVIEW_TEST, "project.yml", "PlainsongUITests/EditorFindAcceptanceTests.swift"}
        steps = planner.plan(edits, watching=True)
        self.assertEqual([step for step in steps if not step.manual], planner.plan([HOSTED_TEST, PREVIEW_TEST]))
        self.assertEqual([step.command[1] for step in steps if step.manual], ["test", "test-hosted"])

    def test_watcher_continues_after_failure_and_keeps_explicit_focus(self):
        focus = {PREVIEW_TEST}
        with patch.object(runner, "snapshot", side_effect=[{}, {"A": 1}, {"A": 1}]), \
                patch.object(runner.time, "sleep"), patch.object(runner, "execute", side_effect=[OSError(), None]) as run, \
                self.assertRaises(StopIteration):
            runner.watch_edits(set(), focus)
        self.assertEqual(focus, {PREVIEW_TEST})
        self.assertEqual([call.args[0] for call in run.call_args_list], planner.plan(focus) * 2)

    def test_failed_batch_waits_for_a_change_before_retrying_unfinished_checks(self):
        first = {PREVIEW_TEST: 1}
        second = "preview-src/test/glass-themes.test.ts"
        both = {**first, second: 1}
        snapshots = [first, first, both, both, first, first]
        with patch.object(runner, "snapshot", side_effect=snapshots), patch.object(runner.time, "sleep"), \
                patch.object(runner, "execute", side_effect=[OSError(), None, None]) as run, self.assertRaises(StopIteration):
            runner.watch_edits(set(), set())
        self.assertEqual([call.args[0] for call in run.call_args_list],
                         planner.plan(first) + planner.plan(both) + planner.plan([second]))


if __name__ == "__main__":
    unittest.main()
