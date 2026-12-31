"""A save retries unfinished checks and schedules its own changes."""
from concurrent.futures import Future
from contextlib import ExitStack, redirect_stderr, redirect_stdout
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import local_tests as runner
from local_test_plan import Step


CORE = "Packages/MarkdownCore/Sources/MarkdownCore/ListEditing.swift"
EDITOR = "Packages/EditorKit/Sources/EditorKit/Editor.swift"
WORKSPACE = "Packages/WorkspaceKit/Sources/WorkspaceKit/Workspace.swift"
CI = "Scripts/ci/change_contracts.py"
PREVIEW = "preview-src/src/asset-path.ts"
SPEC = "preview-src/test/asset-path.test.ts"


class WatchRetryTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(redirect_stderr(io.StringIO()))
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(patch.object(runner, "LOCK", root / "lock"))

    def batch(self, checks, paths, *, fail=None, turn=None):
        checks.include(paths, runner.plan(paths, watching=True))
        self.assertTrue(checks.pending)
        calls = []

        def execute(step):
            calls.append(step)
            if step == fail:
                raise OSError("intentional failure")

        with patch.object(runner, "execute", execute):
            checks.run(turn=turn)
        self.assertEqual(checks.failed, fail is not None)
        self.assertFalse(checks.pending)
        return calls

    def test_retry_rebuilds_editor_and_runs_unstarted_workspace_without_repeating_core(self):
        paths = {CORE, EDITOR, WORKSPACE}
        steps = runner.plan(paths)
        for index in (2, 3):  # EditorKit build or test fails.
            with self.subTest(command=steps[index].command):
                checks = runner.WatchedChecks(native=True)
                self.assertEqual(self.batch(checks, paths, fail=steps[index]), steps[:index + 1])
                self.assertEqual(self.batch(checks, {EDITOR}), runner.plan({EDITOR, WORKSPACE}))

    def test_new_edits_reschedule_passed_checks_and_each_retry_advances(self):
        checks = runner.WatchedChecks(native=True)
        first = runner.plan({CI, CORE, EDITOR})
        self.assertEqual(self.batch(checks, {CI, CORE, EDITOR}, fail=first[-1]), first)
        retry = runner.plan({CORE, EDITOR})
        self.assertEqual(self.batch(checks, {CORE}, fail=retry[-1]), retry[:2] + retry[-1:])
        self.assertEqual(self.batch(checks, {CI}), [runner.plan({CI})[0], retry[-1]])

    def test_typecheck_and_preview_retry_separately_and_preserve_full_preview_scope(self):
        checks = runner.WatchedChecks(native=False)
        paths = {"Scripts/ios/ios-common.sh", PREVIEW}
        tooling, typecheck, vitest = runner.plan(paths)
        self.assertEqual(self.batch(checks, paths, fail=typecheck), [tooling, typecheck])
        self.assertEqual(self.batch(checks, {SPEC}, fail=vitest), [typecheck, vitest])
        self.assertEqual(self.batch(checks, {SPEC}, fail=vitest), [vitest])
        self.assertEqual(self.batch(checks, {PREVIEW}), [typecheck, vitest])

    def test_queued_saves_replan_together_and_widen_a_failed_filter_under_one_lock(self):
        focused = "Packages/MarkdownCore/Tests/MarkdownCoreTests/CompletionEngineTests.swift"
        planner = Mock(wraps=runner.plan)
        checks = runner.WatchedChecks(native=True, planner=planner)
        self.batch(checks, {focused}, fail=runner.plan({focused})[-1])
        checks.include({EDITOR}, runner.plan({EDITOR}))
        turn = Future()
        with ExitStack() as grant:
            grant.enter_context(runner.native_lock())
            turn.set_result(grant)
            with patch.object(runner, "native_lock", side_effect=AssertionError("nested lock")):
                self.assertEqual(self.batch(checks, {CORE}, turn=turn), runner.plan({CORE, EDITOR}))
            self.assertFalse(grant._exit_callbacks)
        calls = [(set(call.args[0]), call.kwargs) for call in planner.call_args_list]
        self.assertIn(({focused, CORE, EDITOR}, {"watching": True}), calls)

    def test_injected_planner_preserves_a_single_test_method_selection(self):
        selected = Step(
            ("swift", "test", "--skip-build", "--filter", r"^EditorKitTests.EditorTests/testOne"),
            "Packages/EditorKit",
            ("EditorKitTests/EditorTests",),
            native=True,
        )
        planner = Mock(return_value=[selected])
        checks = runner.WatchedChecks(native=True, planner=planner)
        calls = []
        checks.include({EDITOR}, [selected])
        with patch.object(runner, "run_timed", side_effect=calls.append):
            checks.run()
        self.assertEqual(calls, [selected])
        planner.assert_called_once_with({EDITOR}, watching=True)

    def test_bundle_level_xctest_success_satisfies_bundle_selection(self):
        class FakeProcess:
            stdout = ["Test Suite 'PlainsongTests.xctest' passed at 0.001 seconds.\n"]

            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def wait(self):
                return 0

        step = Step(("make", "test-hosted"), xctests=("PlainsongTests",), native=True)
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

        step = Step(
            ("make", "test-hosted"),
            xctests=("PlainsongTests/EditorFindHostedGateTests/testFinds",),
            native=True,
        )
        with patch.object(runner.subprocess, "Popen", return_value=FakeProcess()):
            runner.check_xctests(step, runner.ROOT)

    def test_inherited_hosted_targets_are_rejected_without_an_explicit_selection(self):
        step = Step(("make", "test-hosted"), xctests=("PlainsongTests",), native=True)
        with patch.dict(os.environ, {"XCODE_TEST_TARGETS": "PlainsongTests/Old"}, clear=True):
            with self.assertRaisesRegex(ValueError, "XCODE_TEST_TARGETS"):
                runner.execute(step)

    def test_inherited_hosted_environment_is_rejected_before_any_step_runs(self):
        calls = []
        steps = [
            Step(("make", "test-ci-tooling")),
            Step(
                ("make", "test-hosted"),
                xctests=("PlainsongTests/EditorFindHostedGateTests",),
                native=True,
            ),
        ]
        with patch.dict(os.environ, {"XCODE_TEST_PHASE": "build"}), patch.object(
            runner, "execute", side_effect=lambda step: calls.append(step)
        ):
            self.assertFalse(runner.run_steps(steps))
        self.assertEqual(calls, [])
