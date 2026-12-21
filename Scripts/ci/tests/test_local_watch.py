"""Exercise watcher scheduling with real private locks and deterministic saves."""
from concurrent.futures import Future
from contextlib import contextmanager, ExitStack, redirect_stderr, redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
from threading import Event, Lock
import unittest
from unittest.mock import call, patch


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts"))
import local_tests as runner


APP = "App/Document.swift"
PREVIEW = "preview-src/test/asset-path.test.ts"
TOOLING = "Scripts/ios/ios-common.sh"


class WatchSchedulingTests(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.output = self.stack.enter_context(redirect_stdout(io.StringIO()))
        self.stack.enter_context(redirect_stderr(io.StringIO()))
        temporary = self.stack.enter_context(tempfile.TemporaryDirectory())
        self.stack.enter_context(patch.object(runner, "LOCK", Path(temporary) / "lock"))

    def grant(self, turn):
        self.assertFalse(self.locked(), "previous batch still holds the private lock")
        lock = self.stack.enter_context(ExitStack())
        lock.enter_context(runner.native_lock())
        turn.set_result(lock)

    def ready(self, *args, **kwargs):
        turn = Future()
        self.grant(turn)
        return turn

    def locked(self):
        with runner.LOCK.open("a") as probe:
            try:
                runner.fcntl.flock(probe, runner.fcntl.LOCK_EX | runner.fcntl.LOCK_NB)
            except BlockingIOError:
                return True
        return False

    def test_lock_grant_and_non_native_saves_in_the_same_poll(self):
        turn = Future()
        calls = []
        after = {APP: 1, TOOLING: 1, PREVIEW: 1}
        with patch.object(runner, "queue_native_lock", return_value=turn), \
                patch.object(runner, "wait", side_effect=lambda *a, **kw: self.grant(turn)), \
                patch.object(runner, "snapshot", side_effect=[{APP: 1}, after, after]), \
                patch.object(runner.time, "sleep") as sleep, \
                patch.object(runner, "execute", side_effect=lambda step: calls.append((step.command[1], self.locked()))), \
                self.assertRaises(StopIteration):
            runner.watch_edits(set(), set())
        self.assertEqual(calls, [("test-hosted", True), ("test-ios-tooling", False), ("run", False)])
        self.assertIn(call(0.35), sleep.call_args_list)
        self.assertFalse(self.locked())

    def run_mixed_failure(self, native):
        calls = []

        def execute(step):
            calls.append(step.native)
            self.assertEqual(step.native, self.locked())
            if step.native == native and calls.count(native) == 1:
                raise OSError("intentional failure")

        initial = {APP: 1, PREVIEW: 1}
        fixed = {**initial, APP if native else PREVIEW: 2}
        with patch.object(runner, "queue_native_lock", side_effect=self.ready), \
                patch.object(runner, "snapshot", side_effect=[initial, fixed, fixed]), \
                patch.object(runner.time, "sleep"), patch.object(runner, "execute", side_effect=execute), \
                self.assertRaises(StopIteration):
            runner.watch_edits(set(), set())
        self.assertEqual(calls.count(native), 2)
        self.assertEqual(calls.count(not native), 1)
        self.assertEqual(self.output.getvalue().count("Finished the selected checks."), 1)
        self.assertFalse(self.locked())

    def test_failed_preview_does_not_repeat_successful_hosted_tests(self):
        self.run_mixed_failure(False)

    def test_failed_hosted_tests_do_not_repeat_successful_preview(self):
        self.run_mixed_failure(True)

    def test_empty_queued_batch_releases_the_lock(self):
        turn = self.ready()
        self.assertTrue(runner.run_steps([], turn=turn))
        self.assertFalse(self.locked())

    def test_grant_during_an_unrelated_command_is_released_before_waiting(self):
        foreground = Lock()
        released = Event()
        original = runner.native_lock

        @contextmanager
        def observe(**kwargs):
            with original(**kwargs):
                yield
            released.set()

        with patch.object(runner, "native_lock", observe):
            with foreground:
                turn = runner.queue_native_lock(foreground)
                self.assertTrue(released.wait(5))
                self.assertFalse(self.locked())
                self.assertFalse(turn.done())
            with turn.result(timeout=5):
                self.assertTrue(self.locked())
        self.assertFalse(self.locked())

    def test_failed_replan_releases_the_lock(self):
        def broken_plan(*args, **kwargs):
            self.assertTrue(self.locked())
            raise OSError("changed during planning")

        native = runner.WatchedChecks(native=True)
        native.include({APP}, runner.plan([APP]))
        turn = self.ready()
        with patch.object(runner, "plan", side_effect=broken_plan):
            native.run(turn=turn)
        self.assertTrue(native.failed)
        self.assertFalse(self.locked())

    def test_one_shot_run_reacquires_after_an_outside_step(self):
        outside, native = runner.plan([APP, PREVIEW])
        states = []
        with patch.object(runner, "execute", side_effect=lambda step: states.append(self.locked())):
            self.assertTrue(runner.run_steps([native, outside, native]))
        self.assertEqual(states, [True, False, True])
        self.assertFalse(self.locked())

    def test_interrupt_during_snapshot_releases_an_unconsumed_turn(self):
        turn = Future()
        with patch.object(runner, "queue_native_lock", return_value=turn), \
                patch.object(runner, "wait", side_effect=lambda *a, **kw: self.grant(turn)), \
                patch.object(runner, "snapshot", side_effect=[{APP: 1}, KeyboardInterrupt]), \
                self.assertRaises(KeyboardInterrupt):
            runner.watch_edits(set(), set())
        self.assertFalse(self.locked())

    def test_preacquired_lock_rejects_mixed_groups_before_executing_any_steps(self):
        outside, native = runner.plan([APP, PREVIEW])
        for steps in ([outside], [native, outside, native]):
            with self.subTest(steps=steps), patch.object(runner, "execute") as execute:
                turn = self.ready()
                with turn.result():
                    self.assertFalse(runner.run_steps(steps, turn=turn))
                    self.assertFalse(self.locked())
                    execute.assert_not_called()

    def test_snapshot_tolerates_a_directory_replaced_by_a_file(self):
        with patch.object(runner, "working_changes", return_value={"was/subfile"}), \
                patch.object(Path, "lstat", side_effect=NotADirectoryError()):
            self.assertEqual(runner.snapshot(), {"was/subfile": None})
