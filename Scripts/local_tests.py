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
from threading import Thread
import time

from local_test_plan import ROOT, committed_changes, plan, working_changes


LOCK = Path("/private/tmp/plainsong-xcodebuild-test.lock")
PASSED = re.compile(r"Test Case '-\[(\w+)\.(\w+) [^\]]+\]' passed\b")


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


def queue_native_lock():
    # A nonblocking poll can keep losing to later lockf callers. Join the
    # kernel's wait queue once while the foreground keeps handling saves.
    turn = Future()

    def acquire():
        try:
            with ExitStack() as stack:
                stack.enter_context(native_lock(watching=True))
                turn.set_result(stack.pop_all())  # Foreground releases it after the batch.
        except Exception as error:
            turn.set_exception(error)

    # Ctrl-C must be able to exit even when another worktree holds the lock.
    Thread(target=acquire, daemon=True).start()
    return turn


def check_xctests(step, cwd):
    passed = set()
    with subprocess.Popen(step.command, cwd=cwd, stdout=subprocess.PIPE, text=True, errors="replace") as process:
        for line in process.stdout:
            sys.stdout.write(line)
            for module, name in PASSED.findall(line):
                passed.update((module, f"{module}/{name}"))
        if process.wait():
            raise subprocess.CalledProcessError(process.returncode, step.command)
    missing = set(step.xctests) - passed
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


def execute(step):
    if step.command[:2] in (("make", "test"), ("make", "test-hosted")):
        # A shard's test phase would reuse stale products. An inherited skip
        # list could also narrow the advertised selection without notice.
        incompatible = ["XCODE_TEST_PHASE", "XCODE_SKIP_TESTS"]
        if not step.xctests:
            incompatible.append("XCODE_TEST_TARGETS")
        for option in incompatible:
            if os.environ.get(option):
                raise ValueError(f"Unset {option} before running the local selection.")
    if step.command[1].startswith("ios-") and not os.environ.get("IOS_DESTINATION"):
        raise ValueError(f"Set IOS_DESTINATION to an installed simulator for {step}. See docs/ios/build-and-ipa.md.")
    cwd = ROOT / step.directory
    if step.xctests:
        check_xctests(step, cwd)
    elif step.command[0] == "./node_modules/.bin/vitest":
        check_preview(step, cwd)
    else:
        subprocess.run(step.command, cwd=cwd, check=True)


def run(paths, *, dry_run=False, watch_queue=None):
    steps = plan(paths, watching=watch_queue is not None)
    if not steps:
        print("No local changes." if not paths else "Only documentation changed. No tests selected.", flush=True)
        return True
    print(f"Local feedback for {len(paths)} file(s). Run make test before review.", flush=True)
    for step in steps:
        print(f"  {step}", flush=True)
    if dry_run:
        return True
    if watch_queue is not None:
        if any(step.manual for step in steps):
            print("Run once without watch mode to include full, UI and simulator suites.", flush=True)
        steps = [step for step in steps if not step.manual]
        if any(step.native for step in steps):
            watch_queue.update(paths)
        steps = [step for step in steps if not step.native]
    return run_steps(steps, queued=bool(watch_queue))


def run_steps(steps, *, turn=None, queued=False):
    try:
        # Keep each build and its test binary together under one acquisition.
        for native, group in groupby(steps, key=lambda step: step.native):
            lock = nullcontext()
            if native:
                lock = turn.result() if turn else native_lock()
            with lock:
                for step in group:
                    run_timed(step)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Local checks failed. {error}", file=sys.stderr, flush=True)
        return False
    if steps and queued:
        print("Finished checks outside the lock. Native checks pending.", flush=True)
    elif steps:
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
        except FileNotFoundError:
            state[name] = None
    return state


def watch_edits(initial, focus):
    print("Watching local saves. Ctrl-C stops the watcher.", flush=True)
    previous = snapshot()
    pending = focus or (set(previous) | initial)
    failed = set()
    queued = set()
    turn = None
    while True:
        if pending:
            # Keep the pre-run snapshot so edits during a long build queue another pass.
            # A failed step may have stopped the batch before other suites ran.
            batch = focus or (pending | failed)
            failed = set() if run(batch, watch_queue=queued) else batch
            if queued and turn is None:
                turn = queue_native_lock()
            pending = set()
        if turn and turn.done():
            # Include edits made while waiting. A new implementation edit can
            # widen a queued class filter, sharing one incremental build.
            steps = [step for step in plan(queued, watching=True) if step.native and not step.manual]
            if not run_steps(steps, turn=turn):
                failed.update(queued)
            queued.clear()
            turn = None
        while True:
            delay = 0.35 if pending else 1
            if turn:
                wait([turn], timeout=delay)
            else:
                time.sleep(delay)
            current = snapshot()
            if current != previous:
                pending.update(name for name, _ in previous.items() ^ current.items())
                previous = current
            elif pending:
                break
            if turn and turn.done():
                break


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
