"""Select fast local checks by owning test suite. No build or test runs during planning."""
from dataclasses import dataclass
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess


ROOT = Path(__file__).resolve().parents[1]
is_document = runpy.run_path(str(ROOT / "Scripts/ci/docs-only.py"))["is_document"]
PACKAGES = ("MarkdownCore", "EditorKit", "PreviewKit", "WorkspaceKit", "SyntaxKit", "WorkspaceCore")
HOSTED = {"AppTests": "PlainsongTests", "PerformanceTests": "PerformanceTests", "PlainsongUITests": "PlainsongUITests"}
IOS = ("AppIOS/", "AppIOSTests/", "Packages/EditorKitIOS/", "Packages/WorkspaceKitIOS/")
BRIDGE = ("Packages/PreviewKit/Sources/PreviewKit/BridgeMessage.swift",
          "Packages/PreviewKit/Sources/PreviewKit/ExportBridgeMessages.swift")
TEST_CLASS = re.compile(r"^[ \t]*(?:@MainActor\s+)?(?:(?:final\s+)?class|extension)\s+([A-Za-z_]\w*Tests)\b", re.M)
TEST_METHOD = re.compile(r"\bfunc\s+(test[A-Za-z0-9_]*)\s*\(")


@dataclass(frozen=True)
class Step:
    command: tuple
    directory: str = "."
    xctests: tuple = ()  # Required Bundle or Bundle/Class identifiers.
    native: bool = False  # iOS entry points acquire the shared lock themselves.
    manual: bool = False  # Avoid launching UI or simulator suites on save.
    simulator: bool = False

    def __str__(self):
        prefix = "" if self.directory == "." else f"cd {shlex.quote(self.directory)} && "
        return prefix + shlex.join(self.command)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def working_changes():
    # -z preserves whitespace and unusual names. Keep both sides of a move.
    records = git("--no-optional-locks", "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all")
    return {os.fsdecode(record[3:]) for record in records.split(b"\0") if record}


def committed_changes(base):
    revision = git("rev-parse", "--quiet", "--verify", "--end-of-options", base + "^{commit}").decode().strip()
    ancestor = git("merge-base", revision, "HEAD").decode().strip()
    paths = git("diff", "--no-renames", "--name-only", "-z", ancestor, "HEAD", "--")
    return {os.fsdecode(p) for p in paths.split(b"\0") if p}


def test_names(path):
    # Unrecognized files, shared helpers and deleted files widen the whole suite.
    # A file can declare several test classes, none necessarily named after it.
    file = ROOT / path
    if not re.search(r"Tests(?:\+\w+)?\.swift$", path) or not file.is_file() or file.is_symlink():
        return set()
    try:
        text = file.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        # An editor may have replaced or removed the file during planning.
        return set()
    if not re.search(r"\bfunc\s+test\w*\s*\(", text) or re.search(r"@(Test|Suite)\b", text):
        return set()
    names = set(TEST_CLASS.findall(text))
    # Avoid silently dropping a second XCTestCase with an unusual name or
    # declaration, even when the file also contains a familiar class.
    declared = set(re.findall(r"\bclass\s+(\w+)\s*:\s*(?:XCTest\.)?XCTestCase\b", text))
    return names if declared <= names else set()


def hosted_test_names(path):
    """Return method selectors when one XCTest owner is unambiguous."""
    names = test_names(path)
    if len(names) != 1:
        return names
    try:
        text = (ROOT / path).read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return names
    methods = sorted(set(TEST_METHOD.findall(text)))
    if not methods:
        return names
    owner = next(iter(names))
    return {f"{owner}/{method}" for method in methods}


def include(suites, suite, names):
    # Empty selection means the whole suite. It always dominates a filter.
    if suite not in suites or not names:
        suites[suite] = names
    elif suites[suite]:
        suites[suite].update(names)


def selectors(suites):
    return tuple(f"{suite}/{name}" if name else suite
                 for suite, names in sorted(suites.items()) for name in sorted(names or {""}))


def package_steps(package, names):
    directory = "Packages/" + package
    module = package + "Tests"
    # Follow the Makefile's build-then-test split on every run, including watch.
    yield Step(("swift", "build", "--build-tests"), directory, native=True)
    command = ("swift", "test", "--skip-build")
    if names:
        command += ("--filter", rf"^{module}\.({'|'.join(sorted(names))})/")
    yield Step(command, directory, selectors({module: names}), native=True)


def hosted_step(hosted):
    targets = selectors(hosted)
    return Step(("make", "test-hosted", "PLAINSONG_INCREMENTAL_PROJECT=1",
                 "XCODE_TEST_TARGETS=" + " ".join(targets)), xctests=targets, native=True,
                manual="PlainsongUITests" in hosted)


def plan(paths, *, watching=False):
    packages, hosted, preview = {}, {}, {}
    tooling, ios = set(), set()
    full = typecheck = False
    for path in sorted(paths):
        top, _, rest = path.partition("/")
        package, _, relative = rest.partition("/")
        # Editing the project reference alongside a feature is routine (§17).
        # Keep agent.md, fixtures and evidence on the full path.
        if path == "project-reference.md" or is_document(os.fsencode(path)):
            continue
        if path.startswith(IOS):
            ios.add("ios-test")
        elif path.startswith("IOSAcceptanceTests/UI/"):
            ios.add("ios-acceptance")
        elif path.startswith("IOSAcceptanceTests/"):
            # The Mac SwiftPM harness acquires its own lock, without a simulator.
            tooling.add("ios-acceptance-components")
        elif path.startswith("Scripts/ios/PreviewTestHost/"):
            ios.add("ios-preview")
        elif path.startswith("Scripts/ios/"):
            tooling.add("test-ios-tooling")
        elif path.startswith(("Scripts/ci/", ".github/workflows/")) or path in {
            "Scripts/check-diff-whitespace.py", "Scripts/local_test_plan.py", "Scripts/local_tests.py", "Makefile"
        }:
            tooling.add("test-ci-tooling")
            full |= path == "Makefile"
        elif top == "Packages" and package in PACKAGES:
            names = test_names(path) if relative.startswith("Tests/") else set()
            include(packages, package, names)
            if path in BRIDGE:
                include(preview, "vitest", set())
        elif top in HOSTED:
            include(hosted, HOSTED[top], hosted_test_names(path))
        elif path.startswith(("preview-src/", "App/Resources/preview/")):
            test = top == "preview-src" and rest.startswith("test/") and rest.endswith(".test.ts")
            include(preview, "vitest", {rest} if test and (ROOT / path).is_file() else set())
            typecheck |= top == "preview-src" and not rest.startswith("test/")
            if path == "preview-src/src/bridge.ts":
                include(packages, "PreviewKit", set())
        elif top == "App":
            include(hosted, "PlainsongTests", set())
        else:
            # Shared fixtures, build inputs and new areas have no single owner.
            full = True

    steps = [Step(("make", name), native=name == "test-ci-tooling") for name in sorted(tooling)]
    if typecheck:
        steps.append(Step(("npm", "run", "typecheck"), "preview-src"))
    if full:
        steps.append(Step(("make", "test"), native=True, manual=True))
    # On save the full and UI checks require a manual run. Still give feedback
    # for other edits in this batch, even if they share a hosted action.
    if not full or watching:
        if preview:
            steps.append(Step(("./node_modules/.bin/vitest", "run", *sorted(preview["vitest"])), "preview-src"))
        for package in PACKAGES:
            if package in packages:
                steps.extend(package_steps(package, packages[package]))
        if watching and "PlainsongUITests" in hosted:
            steps.append(hosted_step({"PlainsongUITests": hosted.pop("PlainsongUITests")}))
        if hosted:
            steps.append(hosted_step(hosted))
    steps.extend(Step(("make", target), manual=True, simulator=True) for target in sorted(ios))
    return steps
