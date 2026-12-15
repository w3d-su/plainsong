import argparse
import contextlib
import datetime
import gzip
import itertools
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[3]
G = "d3eb8a8234ad88b13fc5791d178bc388b1604185"
BASE = "0ee9e8bbf159c502a4d6d74e43a90e3c43b163d8"
HARNESS = "docs/evidence/2026-12-15-export-typing"
ORDER = "main pdf pdf main pdf main main pdf".split()
REGISTRY = "App/ExportHTMLOperation.swift"


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=ROOT)


def load_harness(directory, direct=False):
    for name in ("inputs.py", "analyze.py", "replay.py", "probe.patch"):
        (directory / name).write_bytes(git("show", f"{G}:{HARNESS}/{name}"))
    analyzer = directory / "analyze.py"
    text = analyzer.read_text()
    for original, replacement in (
        ("and cpu > 0 and count > 0", 'and cpu > 0 and (count > 0 or label in ("pdf", "html"))'),
        ("max(row[1] for row in slices)", 'max((row[1] for row in slices), default="-")'),
        ("max(row[2] for row in slices)", 'max((row[2] for row in slices), default="-")'),
    ):
        if text.count(original) != 1:
            raise ValueError("The pinned interval analysis changed")
        text = text.replace(original, replacement)
    if direct:
        # The direct host emits XCTest's own suite receipt, without xcodebuild's footer.
        footer = 'and "** TEST EXECUTE SUCCEEDED **" in text'
        if text.count(footer) != 1:
            raise ValueError("The pinned launch receipt changed")
        text = text.replace(footer, """and "Test Suite 'Selected tests' passed at " in text""")
    analyzer.write_text(text)
    sys.path.insert(0, str(directory))
    import inputs
    import replay
    inputs.ROOT = ROOT
    return inputs, replay


def supply_observer(source, inputs):
    probe = source / inputs.SCHEDULED
    original = probe.read_text()
    marker = "            controller?.renderTimingObserver = { timing in"
    inputs.require(original.count(marker) == 1, "Unexpected timing hook")
    probe.write_text(original.replace(marker, """            state?.exportHTMLOperations.pdfRenderTimingObserver = { timing in
                XCTAssertNil(phases.render)
                phases.render = timing
            }
""" + marker))
    return {str(file.relative_to(source)): inputs.sha(file.read_bytes())
            for file in sorted((source / "PerformanceTests").rglob("*.swift"))}


def overlay(source, start, end):
    delta = git("diff", "--binary", start, end, "--", "App", "Packages", "project.yml")
    if delta:
        subprocess.run(["git", "apply", "--whitespace=error", "-"], input=delta, cwd=source, check=True,
                       env={**os.environ, "GIT_CEILING_DIRECTORIES": str(source.parent)})


def summarize(archive, replay):
    with gzip.open(archive, "rt") as stream:
        version, size = next(stream).split()
        replay.require(version == "PDF1" and size in ("short", "full"), "Wrong series")
        rows = (line.rstrip("\n").split(" ", 2) for line in stream)
        groups = itertools.groupby(rows, key=lambda row: row[:2])
        launches = []
        for index, arm in enumerate(ORDER, 1):
            identity, records = next(groups, (None, []))
            replay.require(identity == [str(index), arm], f"Wrong launch {index}")
            launches.append((arm, replay.analyze.parse([row[2] for row in records], arm, size == "full")))
        replay.require(next(groups, None) is None, "Unexpected extra launch")
    replay.analyze.report(launches)


def build(work, output, manifest, options, inputs, replay):
    source = work / "source"
    original = inputs.prepare(source)
    overlay(source, inputs.MAIN, BASE)
    manifest["tests"] = supply_observer(source, inputs)
    changed = {name for name in original if original[name] != manifest["tests"][name]}
    inputs.require(changed == {inputs.SCHEDULED}, "Unexpected probe change")
    packages = work / "SourcePackages"
    if options.packages:
        subprocess.run(["cp", "-cR", options.packages.resolve(), packages], check=True)
        replay.check_packages(source, packages)
    command = ["xcodebuild", "-project", str(source / "Plainsong.xcodeproj"), "-scheme", "PerformanceTests",
               "-configuration", "Release", "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
               "-clonedSourcePackagesDirPath", str(packages), "-packageCachePath", str(work / "SPMCache"),
               *replay.SETTINGS, "-derivedDataPath", str(work / "DD"), "ENABLE_TESTABILITY=YES", "ONLY_ACTIVE_ARCH=YES",
               "ARCHS=arm64", "COMPILER_INDEX_STORE_ENABLE=NO", "DEBUG_INFORMATION_FORMAT=dwarf", "build-for-testing"]
    manifest["build"] = command
    registry = source / REGISTRY
    original_registry = registry.read_bytes()
    marker = b"struct ExportHTMLOperationRegistry {"
    inputs.require(original_registry.count(marker) == 1, "Registry moved")
    registry.write_bytes(original_registry.replace(marker, marker +
                        b"\n    var pdfRenderTimingObserver: (@MainActor (PreviewRenderTiming) -> Void)?"))
    for arm in ("main", "pdf"):
        if arm == "pdf":
            registry.write_bytes(original_registry)
            overlay(source, BASE, manifest["pdf"])
        replay.run(["make", "generate"], source, output / f"generate-{arm}.log", 90)
        log = output / f"build-{arm}.log"
        replay.run(command, source, log, 1200)
        replay.check_packages(source, packages)
        required = {REGISTRY, "App/AppState+ExportHTML.swift"}
        if arm == "main":
            required.update(inputs.PROBES)
        else:
            required.update(["App/ExportPDFWorker.swift", "App/ExportPDFTransport.swift"])
        text = log.read_text(errors="replace")
        replay.verify_build(text, required)
        for path, digest in manifest["tests"].items():
            inputs.require(inputs.sha((source / path).read_bytes()) == digest, path)
        product = replay.snapshot(work, arm)
        product["buildLogSHA256"] = inputs.sha(log.read_bytes())
        helper = work / arm / replay.APP_BINARY.parent / "PlainsongPDFRenderer"
        inputs.require(helper.is_file() == (arm == "pdf"), "Incorrect embedded renderer")
        if helper.is_file():
            inputs.require("-module-name PlainsongPDFRenderer -O " in text and
                           any(line.startswith("SwiftCompile normal arm64 ") and "PlainsongPDFRenderer.swift" in line
                               for line in text.splitlines()), "Missing optimized renderer compile")
            subprocess.run(["codesign", "--verify", "--strict", helper], check=True)
            rights = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", helper],
                                             stderr=subprocess.PIPE)
            product["entitlements"] = plistlib.loads(rights)
            inputs.require(product["entitlements"] == {"com.apple.security.app-sandbox": True,
                                                       "com.apple.security.inherit": True}, "Unexpected renderer sandbox")
            product["helperText"] = executable_text(helper, inputs)
            product["helper"] = inputs.sha(helper.read_bytes())
            inputs.require(product["app"] != manifest["products"]["main"]["app"], "Repeated host")
        manifest["products"][arm] = product
        replay.save_manifest(output, manifest)


def executable_text(helper, inputs):
    return inputs.sha(subprocess.check_output(["otool", "-arch", "arm64", "-X", "-s", "__TEXT", "__text", helper]))


def direct_launch(folder, replay, full):
    """Run the built, signed XCTest host when Xcode's LaunchServices launcher aborts."""
    developer = Path(subprocess.check_output(["xcode-select", "-p"], text=True).strip())
    platform = developer / "Platforms/MacOSX.platform/Developer"
    products = folder / "Release"
    host = folder / replay.analyze.HOST
    frameworks = host / "Contents/Frameworks"
    environment = dict(os.environ,
                       DYLD_FRAMEWORK_PATH=f"{products}:{products}/PackageFrameworks:"
                                           f"{developer.parent}/SharedFrameworks:{platform}/Library/Frameworks",
                       DYLD_LIBRARY_PATH=f"{products}:{platform}/usr/lib",
                       DYLD_INSERT_LIBRARIES=str(frameworks / "libXCTestBundleInject.dylib"),
                       XCTestConfigurationFilePath="", XCInjectBundleInto="unused",
                       XCTestBundlePath="Contents/PlugIns/PerformanceTests.xctest",
                       XCInjectBundle=str(host / "Contents/PlugIns/PerformanceTests.xctest"),
                       PLAINSONG_EXPORT_INPUT="1", PLAINSONG_FULL_PDF="1" if full else "0")
    return [str(folder / replay.APP_BINARY), "-XCTest", "PerformanceTests." + replay.analyze.CASE], environment


def measure(work, output, manifest, options, inputs, replay):
    full = options.full_pdf
    records = ["PDF1 full" if full else "PDF1 short"]
    environment = dict(os.environ, TEST_RUNNER_PLAINSONG_EXPORT_INPUT="1",
                       TEST_RUNNER_PLAINSONG_FULL_PDF="1" if full else "0")
    for index, arm in enumerate(ORDER, 1):
        folder = work / arm
        product = manifest["products"][arm]
        spec = folder / product["spec"]
        for name, item in (("spec_sha", spec), ("app", folder / replay.APP_BINARY), ("test", folder / replay.TEST_BINARY)):
            replay.require(replay.sha(item.read_bytes()) == product[name], f"Changed {arm} {name}")
        if arm == "pdf":
            helper = folder / replay.APP_BINARY.parent / "PlainsongPDFRenderer"
            inputs.require(inputs.sha(helper.read_bytes()) == product["helper"], "Changed renderer executable")
            inputs.require(executable_text(helper, inputs) == product["helperText"], "Changed renderer code")
        command = ["xcodebuild", "-xctestrun", str(spec), *replay.SETTINGS, "-derivedDataPath", str(work / "DD"),
                   "test-without-building", "-only-testing:PerformanceTests/" + replay.analyze.CASE]
        if options.direct:
            command, environment = direct_launch(folder, replay, full)
        log = output / f"launch-{index:02}-{arm}.log"
        load = replay.admit(output, options.max_load)
        replay.run(command, work / "source", log, 360 if full else 150, environment)
        rows = replay.analyze.extract(log, folder / replay.analyze.HOST)
        replay.analyze.parse(rows, arm, full)
        records.extend(f"{index} {arm} {row}" for row in rows)
        manifest["launches"].append(dict(arm=arm, load=load, log=log.name, sha256=replay.sha(log.read_bytes())))
        replay.save_manifest(output, manifest)
    archive = output / "samples.txt.gz"
    archive.write_bytes(gzip.compress(("\n".join(records) + "\n").encode(), mtime=0))
    with (output / "summary.tsv").open("w") as stream, contextlib.redirect_stdout(stream):
        summarize(archive, replay)


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--compare", help="candidate git revision")
    mode.add_argument("--summarize", type=Path)
    parser.add_argument("--scratch", type=Path, default=Path("/private/tmp"))
    parser.add_argument("--packages", type=Path)
    parser.add_argument("--full-pdf", action="store_true")
    parser.add_argument("--direct", action="store_true", help="launch both built XCTest hosts directly")
    parser.add_argument("--max-load", type=float, help="one-minute load ceiling for every launch")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        inputs, replay = load_harness(Path(temp), options.direct)
        if options.summarize:
            return summarize(options.summarize, replay)
        with open(replay.LOCK, "a") as lease:
            replay.acquire(lease, False)
            candidate = git("rev-parse", "--verify", options.compare + "^{commit}").decode().strip()
            inputs.require(git("merge-base", BASE, candidate).decode().strip() == BASE, "Wrong base")
            inputs.require(not git("diff", "--name-only", inputs.MAIN, candidate, "--", "Package.resolved",
                                   "PerformanceTests", "Fixtures"), "Inputs changed")
            output = Path(tempfile.mkdtemp(prefix="pdf-input-", dir=options.scratch.resolve()))
            print(output, flush=True)
            manifest = dict(main=BASE, pdf=candidate, harness=G, order=ORDER, fullPDF=options.full_pdf,
                            products={}, launches=[], fixture=inputs.FIXTURE_SHA,
                            direct=options.direct, maxLoad=options.max_load,
                            started=datetime.datetime.now().astimezone().isoformat(),
                            macOS=subprocess.check_output(["sw_vers"], text=True).strip(),
                            xcode=subprocess.check_output(["xcodebuild", "-version"], text=True).strip())
            with tempfile.TemporaryDirectory(dir=output) as directory:
                build(Path(directory), output, manifest, options, inputs, replay)
                measure(Path(directory), output, manifest, options, inputs, replay)


if __name__ == "__main__":
    main()
