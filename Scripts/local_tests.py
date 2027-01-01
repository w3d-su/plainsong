#!/usr/bin/env python3
"""Run focused checks for local edits. Use make test for the complete Mac suite."""
import argparse
from concurrent.futures import Future, wait
from contextlib import contextmanager, ExitStack, nullcontext
import fcntl
from itertools import groupby
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from threading import Lock, Thread
import time

from local_test_plan import ROOT, committed_changes, plan, working_changes


LOCK = Path("/private/tmp/plainsong-xcodebuild-test.lock")
PASSED = re.compile(r"Test Case '-\[(\w+)\.(\w+) ([^\]]+)\]' passed\b")
SUITE_PASSED = re.compile(r"Test Suite '([^']+)' passed\b")


@contextmanager
def native_lock(*, watching=False):
    # Same advisory lock as macOS lockf -k.
    with LOCK.open("a") as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            note = " Still watching for saves." if watching else ""
            print(f"Waiting for {LOCK} …{note}", flush=True)
            start = time.monotonic()
            fcntl.flock(stream, fcntl.LOCK_EX)
            print(f"Waited {time.monotonic() - start:.2f}s for native tests.", flush=True)
        yield


def queue_native_lock(foreground=None):
    # A nonblocking poll can keep losing to later lockf callers. Join the
    # kernel's wait queue once while the foreground keeps handling saves.
    turn = Future()
    foreground = foreground or Lock()

    def acquire():
        try:
            while not turn.cancelled():
                with ExitStack() as stack:
                    stack.enter_context(native_lock(watching=True))
                    if foreground.acquire(blocking=False):
                        try:
                            if not turn.cancelled():
                                turn.set_result(stack.pop_all())
                        finally:
                            foreground.release()
                        return
                # The lock became available during an unrelated command.
                # Release it before waiting for the foreground to finish.
                with foreground:
                    pass
        except Exception as error:
            with foreground:
                if not turn.cancelled():
                    turn.set_exception(error)

    # Ctrl-C must be able to exit even when another worktree holds the lock.
    Thread(target=acquire, daemon=True).start()
    return turn


def check_xctests(step, cwd):
    passed = set()
    with subprocess.Popen(step.command, cwd=cwd, stdout=subprocess.PIPE, text=True, errors="replace") as process:
        for line in process.stdout:
            sys.stdout.write(line)
            for module, name, method in PASSED.findall(line):
                passed.add(f"{module}/{name}/{method}")
            for suite in SUITE_PASSED.findall(line):
                bundle = suite.removesuffix(".xctest")
                if bundle in step.xctests:
                    passed.add(bundle)
        if process.wait():
            raise subprocess.CalledProcessError(process.returncode, step.command)
    missing = {
        target for target in step.xctests
        if not any(
            result == target
            or result.startswith(target + "/")
            for result in passed
        )
    }
    if missing:
        raise ValueError("No passing XCTest observed for " + ", ".join(sorted(missing)))


def check_preview(step, cwd):
    if not (cwd / step.command[0]).is_file():
        raise ValueError("Install preview dependencies with (cd preview-src && npm ci).")
    with tempfile.TemporaryDirectory(prefix="plainsong-vitest-") as directory:
        report = Path(directory) / "results.json"
        # Keep terminal diagnostics and require a real passing test in each requested file.
        subprocess.run([*step.command, "--reporter=default", "--reporter=json", f"--outputFile.json={report}"],
                       cwd=cwd, check=True)
        data = json.loads(report.read_bytes())
        passed = {Path(suite["name"]).resolve() for suite in data["testResults"]
                  if any(case["status"] == "passed" for case in suite["assertionResults"])}
        missing = {name for name in step.command[2:] if (cwd / name).resolve() not in passed}
        if not passed or missing:
            raise ValueError("No passing Vitest cases for " + (", ".join(sorted(missing)) or "preview-src"))


def validate_step(step):
    if step.command[:2] in (("make", "test"), ("make", "test-hosted")):
        # A shard's test phase would reuse stale products. An inherited skip
        # list could also narrow the advertised selection without notice.
        incompatible = ["XCODE_TEST_PHASE", "XCODE_SKIP_TESTS", "XCODE_TEST_TARGETS"]
        for option in incompatible:
            if option == "XCODE_TEST_TARGETS" and any(
                argument.startswith("XCODE_TEST_TARGETS=") for argument in step.command
            ):
                continue
            if os.environ.get(option):
                raise ValueError(f"Unset {option} before running the local selection.")
    if step.simulator and not os.environ.get("IOS_DESTINATION"):
        raise ValueError(f"Set IOS_DESTINATION to an installed simulator for {step}. See docs/ios/build-and-ipa.md.")


def execute(step):
    validate_step(step)
    cwd = ROOT / step.directory
    if step.xctests:
        check_xctests(step, cwd)
    elif step.command[0] == "./node_modules/.bin/vitest":
        check_preview(step, cwd)
    else:
        subprocess.run(step.command, cwd=cwd, check=True)


def select_steps(paths, *, watching=False):
    steps = plan(paths, watching=watching)
    if not steps:
        print("No local changes." if not paths else "Only documentation changed. No tests selected.", flush=True)
        return []
    print(f"Local feedback for {len(paths)} file(s). Run make test before review.", flush=True)
    for step in steps:
        print(f"  {step}", flush=True)
    if watching:
        if any(step.manual for step in steps):
            print("Run once without watch mode to include full, UI and simulator suites.", flush=True)
        steps = [step for step in steps if not step.manual]
    return steps


def run(paths, *, dry_run=False):
    steps = select_steps(paths)
    return dry_run or run_steps(steps)


def run_steps(steps, *, turn=None, watching=False):
    try:
        # A granted turn owns exactly one native batch. Include replanning and
        # empty selections in its lifetime, and validate before the first step.
        with turn.result() if turn is not None else nullcontext():
            steps = list(steps)
            if turn is not None and any(not s.native or s.manual for s in steps):
                raise ValueError("A queued turn requires automatic native checks only.")
            for step in steps:
                validate_step(step)
            for native, group in groupby(steps, key=lambda step: step.native):
                with native_lock() if native and turn is None else nullcontext():
                    for step in group:
                        run_timed(step)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Local checks failed. {error}", file=sys.stderr, flush=True)
        return False
    if steps and not watching:
        print("Finished the selected checks.", flush=True)
    return True


def run_timed(step):
    print(f"==> {step}", flush=True)
    started = time.monotonic()
    try:
        execute(step)
    finally:
        print(f"    {time.monotonic() - started:.2f}s elapsed", flush=True)


def snapshot():
    # Repeated saves don't change Git's status code. Stat only dirty files.
    state = {}
    for name in working_changes():
        try:
            stat = (ROOT / name).lstat()
            state[name] = (stat.st_ino, stat.st_mtime_ns, stat.st_size)
        except OSError:
            # A save can remove a file or replace its parent between Git and lstat.
            state[name] = None
    return state


class WatchedChecks:
    """Retry a failed group on the next save without repeating the other group."""

    def __init__(self, *, native, planner=None):
        self.native = native
        self.planner = planner
        self.paths = set()
        self.failed = False
        self._successful_steps = set()

    def include(self, paths, steps):
        self.failed = False
        selected = [step for step in steps if step.native == self.native]
        if selected:
            self.paths.update(paths)
            self._successful_steps.difference_update(self._step_key(step) for step in selected)

    @property
    def pending(self):
        return bool(self.paths) and not self.failed

    @staticmethod
    def _step_key(step):
        command = step.command
        if command[:2] in (("swift", "build"), ("swift", "test")):
            return ("swift", step.directory, command[1])
        if command[:2] == ("./node_modules/.bin/vitest", "run"):
            return ("vitest", step.directory)
        if command[:2] == ("npm", "run"):
            return ("npm", step.directory, command[2] if len(command) > 2 else "")
        if command[:2] == ("make", "test-hosted"):
            bundles = tuple(sorted({name.partition("/")[0] for name in step.xctests}))
            return ("hosted", bundles)
        return ("command", step.directory, command)

    def steps(self):
        # Replan once for the combined saves. A bridge edit can affect both
        # groups, but a retry always stays within the group that failed.
        planned = (self.planner or plan)(set(self.paths), watching=True)
        return [
            step for step in planned
            if not step.manual
            and step.native == self.native
            and self._step_key(step) not in self._successful_steps
        ]

    def run(self, *, turn=None):
        try:
            with turn.result() if turn is not None else (
                native_lock() if self.native else nullcontext()
            ):
                # Replan inside the lock's lifetime, so a failed plan releases it.
                steps = self.steps()
                for step in steps:
                    validate_step(step)
                for step in steps:
                    run_timed(step)
                    self._successful_steps.add(self._step_key(step))
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            print(f"Local checks failed. {error}", file=sys.stderr, flush=True)
            self.failed = True
            return
        self.failed = False
        self.paths.clear()
        self._successful_steps.clear()


def watch_edits(initial, focus):
    print("Watching local saves. Ctrl-C stops the watcher.", flush=True)
    previous = snapshot()
    changes = set(focus) or (set(previous) | initial)
    native = WatchedChecks(native=True)
    outside = WatchedChecks(native=False)
    foreground = Lock()
    turn = None
    settled = True
    try:
        while True:
            if changes:
                paths = set(focus or changes)
                steps = select_steps(paths, watching=True)
                native.include(paths, steps)
                outside.include(paths, steps)
                changes.clear()
            # The worker hands off the lock under the same guard. Consume it
            # before any preview or self-locking command, even on a simultaneous save.
            ran = False
            with foreground:
                if turn is not None and turn.done():
                    native.run(turn=turn)
                    turn = None
                    ran = True
                if settled and outside.pending:
                    outside.run()
                    ran = True
            if ran:
                if native.failed or outside.failed:
                    print("Some checks failed. The next save will retry them.", flush=True)
                elif native.pending:
                    print("Finished checks outside the lock. Native checks pending.", flush=True)
                elif not outside.pending:
                    print("Finished the selected checks.", flush=True)
            if settled and native.pending and turn is None:
                turn = queue_native_lock(foreground)
                if turn.done():
                    continue

            # Retain the pre-run snapshot. A grant can interrupt a burst of
            # saves for native work without bypassing the debounce for preview.
            while True:
                if settled and turn is not None:
                    wait([turn], timeout=1)
                else:
                    time.sleep(1 if settled else 0.35)
                current = snapshot()
                if current != previous:
                    changes.update(name for name, _ in previous.items() ^ current.items())
                    previous = current
                    settled = False
                elif not settled:
                    settled = True
                    break
                if turn is not None and turn.done():
                    break
    finally:
        # An interrupted snapshot can leave a grant unconsumed.
        with foreground:
            if turn is not None and not turn.cancel() and turn.exception() is None:
                turn.result().close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--plan", action="store_true", help="show the selection without running tests")
    action.add_argument("--watch", action="store_true", help="run now and after local saves")
    parser.add_argument("--base", default=os.environ.get("TEST_BASE"),
                        help="also include commits since the merge base with this ref (TEST_BASE)")
    parser.add_argument("--file", default=os.environ.get("TEST_FILE"),
                        help="focus on this repository-relative file instead of the diff (TEST_FILE)")
    args = parser.parse_args()
    if args.base and args.file:
        parser.error("choose either TEST_FILE or TEST_BASE")
    focus = set()
    if args.file:
        path = Path(args.file)
        if path.is_absolute() or ".." in path.parts or not (ROOT / path).is_file():
            parser.error("TEST_FILE must name an existing file relative to the repository root")
        focus.add(path.as_posix())
    committed = committed_changes(args.base) if args.base else set()
    if args.watch:
        watch_edits(committed, focus)
    return 0 if run(focus or working_changes() | committed, dry_run=args.plan) else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Cannot select local tests. {error}")
