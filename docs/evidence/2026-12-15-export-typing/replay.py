import argparse
import contextlib
import datetime
import fcntl
import gzip
import json
import math
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import time

import analyze
from inputs import CACHE, FIXTURE, FIXTURE_SHA, FOUR, HERE, PAIR, PINS, PROBES, arms, prepare, require, sha, test_hashes


LOCK = "/private/tmp/plainsong-xcodebuild-test.lock"
TEST_BUNDLE = analyze.HOST / "Contents/PlugIns/PerformanceTests.xctest/Contents"
APP_BINARY = analyze.HOST / "Contents/MacOS/Plainsong"
TEST_BINARY = TEST_BUNDLE / "MacOS/PerformanceTests"
SETTINGS = ["-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO", "-jobs", "4"]


def save_manifest(output, manifest):
    (output / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")


def check():
    with tempfile.TemporaryDirectory(prefix="export-typing-check-") as temp:
        source = Path(temp) / "source"
        tests = prepare(source, lightweight=True)
        print("Pinned commits", PINS)
        print("Probe SHA-256", PROBES)
        for name, paths in arms(source, True, tests):
            print(name, len(paths), "product paths,", len(tests), "matching Swift test sources")


def run(command, cwd, log, timeout, environment=None):
    print(log.name, flush=True)
    with log.open("xb") as stream:
        subprocess.run(command, cwd=cwd, env=environment, check=True,
                       stdout=stream, stderr=subprocess.STDOUT, timeout=timeout)


def verify_build(text, required):
    require("** TEST BUILD SUCCEEDED **" in text, "Missing build-for-testing receipt")
    compilation = "\n".join(line for line in text.splitlines() if line.startswith("SwiftCompile normal arm64 "))
    for path in required:
        module = ("Plainsong" if path.startswith("App/") else
                  "PerformanceTests" if path.startswith("PerformanceTests/") else path.split("/")[1])
        require(Path(path).name in compilation and f"-module-name {module} -O " in text,
                f"No optimized compile receipt for {path}")


def check_packages(source, packages):
    pins = json.loads((source / "Package.resolved").read_bytes())["pins"]
    checkouts = {path.name.lower(): path for path in (packages / "checkouts").iterdir()}
    for pin in pins:
        checkout = checkouts.get(pin["identity"])
        require(checkout and checkout.is_dir(), f"Missing package {pin['identity']}")
        command = ["git", "--no-optional-locks", "-C", checkout]
        revision = subprocess.check_output([*command, "rev-parse", "HEAD"], text=True).strip()
        require(revision == pin["state"]["revision"] and not subprocess.check_output(
            [*command, "status", "--porcelain", "--untracked-files=normal"]), f"Unpinned checkout {checkout}")


def snapshot(work, arm):
    products = work / "DD/Build/Products"
    destination = work / arm
    destination.mkdir()
    specs = list(products.glob("PerformanceTests_*.xctestrun"))
    require(len(specs) == 1, "Expected one PerformanceTests manifest")
    subprocess.run(["cp", "-cR", products / "Release", destination], check=True)
    spec = destination / specs[0].name
    shutil.copyfile(specs[0], spec)
    require(sha((destination / TEST_BUNDLE / "Resources" / FIXTURE).read_bytes()) == FIXTURE_SHA,
            f"Wrong fixture in {arm}")
    return {"app": sha((destination / APP_BINARY).read_bytes()),
            "test": sha((destination / TEST_BINARY).read_bytes()),
            "spec": spec.name, "spec_sha": sha(spec.read_bytes())}


def build(work, output, manifest, options):
    source = work / "source"
    tests = prepare(source)
    manifest["tests"] = tests
    manifest["packages"] = sha((source / "Package.resolved").read_bytes())
    if options.packages:
        subprocess.run(["cp", "-cR", options.packages.resolve(), work / "SourcePackages"], check=True)
        check_packages(source, work / "SourcePackages")
    command = ["xcodebuild", "-project", str(source / "Plainsong.xcodeproj"), "-scheme", "PerformanceTests",
               "-configuration", "Release", "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
               "-clonedSourcePackagesDirPath", str(work / "SourcePackages"), "-packageCachePath", str(work / "SPMCache"),
               *SETTINGS, "-derivedDataPath", str(work / "DD"), "ENABLE_TESTABILITY=YES", "ONLY_ACTIVE_ARCH=YES",
               "ARCHS=arm64", "COMPILER_INDEX_STORE_ENABLE=NO", "DEBUG_INFORMATION_FORMAT=dwarf", "build-for-testing"]
    manifest["build"] = command
    prior = {}
    for arm, sources in arms(source, options.four, tests):
        run(["make", "generate"], source, output / f"generate-{arm}.log", 60)
        log = output / f"build-{arm}.log"
        run(command, source, log, 1200)
        check_packages(source, work / "SourcePackages")
        changed = {path for path in sources if prior.get(path) != sources[path]}
        verify_build(log.read_text(errors="replace"), changed if prior else changed | PROBES.keys())
        lists = list((work / "DD/Build/Intermediates.noindex").glob(
            "EditorKit.build/Release/*/Objects-normal/arm64/EditorKit.SwiftFileList"))
        require(len(lists) == 1 and (Path(CACHE).name in lists[0].read_text()) == (CACHE in sources),
                f"EditorNativeSourceCache compilation mismatch in {arm}")
        require(test_hashes(source) == tests and all(sha((source / path).read_bytes()) == digest
                                                    for path, digest in sources.items()), "Source changed during build")
        product = snapshot(work, arm)
        require(all(item["app"] != product["app"] for item in manifest["products"].values()),
                f"Repeated app binary for {arm}")
        manifest["products"][arm] = dict(product, sources=sources, freeBytes=shutil.disk_usage(work).free,
                                          buildLogSHA=sha(log.read_bytes()))
        save_manifest(output, manifest)
        prior = sources
    binaries = {item["test"] for item in manifest["products"].values()}
    manifest["identicalTestExecutables"] = len(binaries) == 1
    print("Distinct test executable hashes", len(binaries), flush=True)
    if len(binaries) > 1:
        print("Test executables differ. Review manifest.json before attributing a timing change.", flush=True)
    save_manifest(output, manifest)


def admit(output, ceiling):
    until = time.monotonic() + 120
    while True:
        load = os.getloadavg()[0]
        busy = subprocess.run(["pgrep", "-x", "xcodebuild|swift-frontend|swift-build|clang|ld"],
                              capture_output=True, text=True)
        require(busy.returncode in (0, 1), busy.stderr)
        with (output / "admission.log").open("a") as stream:
            print(time.time(), load, busy.stdout.split(), file=stream)
        if not busy.stdout and (ceiling is None or load <= ceiling):
            return load
        if time.monotonic() >= until:
            raise SystemExit("Admission timeout, partial run only. See admission.log")
        time.sleep(5)


def measure(work, output, manifest, options):
    environment = dict(os.environ, TEST_RUNNER_PLAINSONG_EXPORT_INPUT="1",
                       TEST_RUNNER_PLAINSONG_FULL_PDF="1" if options.full_pdf else "0")
    for index, arm in enumerate(manifest["order"], 1):
        product = manifest["products"][arm]
        folder = work / arm
        spec = folder / product["spec"]
        require(sha(spec.read_bytes()) == product["spec_sha"]
                and sha((folder / APP_BINARY).read_bytes()) == product["app"]
                and sha((folder / TEST_BINARY).read_bytes()) == product["test"], f"Changed product {arm}")
        command = ["xcodebuild", "-xctestrun", str(spec), *SETTINGS, "-derivedDataPath", str(work / "DD"),
                   "test-without-building", "-only-testing:PerformanceTests/" + analyze.CASE]
        log = output / f"launch-{index:02}-{arm}.log"
        load = admit(output, options.max_load)
        run(command, work / "source", log, 360 if options.full_pdf else 120, environment)
        rows = analyze.extract(log, folder / analyze.HOST)
        analyze.parse(rows, arm, options.full_pdf)
        manifest["launches"].append(dict(arm=arm, load=load, log=log.name, sha256=sha(log.read_bytes()),
                                         host=str(folder / analyze.HOST), command=command))
        save_manifest(output, manifest)
    archive = output / "samples.txt.gz"
    archive.write_bytes(gzip.compress(analyze.from_logs(output), mtime=0))
    summary = output / "summary.tsv"
    with summary.open("w") as stream, contextlib.redirect_stdout(stream):
        analyze.report(analyze.read(archive))
    manifest["artifacts"] = {file.name: sha(file.read_bytes()) for file in (archive, summary)}
    save_manifest(output, manifest)
    print("Validated", len(manifest["launches"]), "launches.", summary)


def acquire(lease, no_wait):
    try:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        if no_wait:
            print("Shared Xcode lock busy. No build started.", file=sys.stderr)
            raise SystemExit(75)
        print("Waiting for the shared Xcode lock.", flush=True)
        fcntl.flock(lease, fcntl.LOCK_EX)


def experiment(options):
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "Requires arm64 macOS")
    require(os.environ.get("PLAINSONG_XCODEBUILD_LOCK", LOCK) == LOCK, f"Use {LOCK}")
    with open(LOCK, "a") as lease:
        acquire(lease, options.no_wait)
        output = Path(tempfile.mkdtemp(prefix="export-typing-", dir=options.scratch.resolve()))
        free = shutil.disk_usage(output).free
        print("Evidence", output, f"({free / 2**30:.2f} GiB free)", flush=True)
        manifest = dict(pins=PINS, fixture=FIXTURE_SHA, order=FOUR if options.four else PAIR,
                        fullPDF=options.full_pdf, maxLoad=options.max_load, products={}, launches=[],
                        started=datetime.datetime.now().astimezone().isoformat(), freeBytes=free,
                        macOS=subprocess.check_output(["sw_vers"], text=True).strip(),
                        hardware=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                        xcode=subprocess.check_output(["xcodebuild", "-version"], text=True).strip(),
                        xcodegen=subprocess.check_output(["xcodegen", "--version"], text=True).strip(),
                        runner={file: sha((HERE / file).read_bytes())
                                for file in ("replay.py", "analyze.py", "inputs.py", "probe.patch")})
        save_manifest(output, manifest)
        with tempfile.TemporaryDirectory(prefix="build-", dir=output) as directory:
            work = Path(directory)
            build(work, output, manifest, options)
            measure(work, output, manifest, options)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Pinned Release export and typing replay")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--check", action="store_true", help="tiny source assembly only, no Xcode or lock")
    action.add_argument("--run", action="store_true", help="build and measure under the shared Xcode lock")
    parser.add_argument("--scratch", type=Path, default=Path("/private/tmp"), help="existing APFS parent for --run")
    parser.add_argument("--four", action="store_true", help="include editor-only and export-only arms")
    parser.add_argument("--no-wait", action="store_true", help="exit 75 if another native run holds the lock")
    parser.add_argument("--full-pdf", action="store_true", help="replace 132,076 B PDF input with 1,048,962 B")
    parser.add_argument("--packages", type=Path, help="APFS-clone a matching Xcode SourcePackages directory")
    parser.add_argument("--max-load", type=float, help="optional one-minute ceiling before each launch")
    args = parser.parse_args()
    if args.max_load is not None and (not math.isfinite(args.max_load) or args.max_load <= 0):
        parser.error("--max-load must be finite and positive")
    if args.check:
        check()
    else:
        experiment(args)
