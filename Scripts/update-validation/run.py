"""Run the local recovery and updater probes in disposable hosted test products."""

import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import uuid

from observations import FeedServer, HeldRequest, observation, order, recovery_evidence, summary


ROOT = Path(__file__).resolve().parents[2]
TESTS = {
    "recovery": "PlainsongTests/UpdateRecoveryAppTests/testWarmRecoverySurvivesRefusedTerminationAndRelaunch",
    "smoke": "PerformanceTests/UpdateValidationSmokeTests/testBackgroundRequest",
    "typing": ("PerformanceTests/AppBackedEditorPerformanceTests/"
               "testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget"),
    "memory": "PerformanceTests/PerformanceBudgetTests/testZZZMemoryWithEightWarmSessionsAndTwoLiveWebViewsStaysUnderBudget",
}
DESTINATION = f"platform=macOS,arch={platform.machine()}"


def save(file, data):
    file.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT).decode().strip()


def project(source, run, feed):
    paths = ["App", "AppTests/UpdateRecoveryAppTests.swift", "AppIOS", "AppIOSTests", "PerformanceTests", "PlainsongUITests",
             "IOSAcceptanceTests", "Packages", "Fixtures", "LICENSE", "AGENTS.md", "agent.md",
             "Scripts/performance-required-resources.txt", "Scripts/ios/PreviewTestHost", "Package.resolved"]
    for name in git("ls-files", "-co", "--exclude-standard", "-z", "--", *paths).split("\0"):
        if name and (ROOT / name).is_file():
            destination = source / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, destination)
    spec = (ROOT / "project.yml").read_text()
    overrides = {
        "        - PlainsongUITests\n        - PlainsongTests\n        - PerformanceTests\n":
            "        - PlainsongTests\n",
        "        PRODUCT_BUNDLE_IDENTIFIER: app.plainsong.editor\n":
            f"        PRODUCT_BUNDLE_IDENTIFIER: app.plainsong.editor.updategate-{run}\n",
        '        SUFeedURL: "https://w3d-su.github.io/plainsong/appcast.xml"':
            f'        SUFeedURL: "{feed}"\n'
            "        SUEnableAutomaticChecks: true\n"
            "        SUAutomaticallyUpdate: false\n"
            "        NSAppTransportSecurity:\n"
            "          NSAllowsLocalNetworking: true",
    }
    for old, new in overrides.items():
        if spec.count(old) != 1:
            raise ValueError("cannot isolate this project.yml")
        spec = spec.replace(old, new)
    (source / "project.yml").write_text(spec)
    subprocess.run([ROOT / "Scripts/generate-project.sh", source], check=True, cwd=source)
    info = plistlib.loads((source / "App/Info.plist").read_bytes())
    validate_feed(info, feed, run)


def validate_feed(info, feed, run):
    port = urlsplit(feed).port
    if not port or feed != f"http://localhost:{port}/{run}/appcast.xml":
        raise ValueError("isolated updates require this run's loopback URL")
    expected = {"SUFeedURL": feed, "SUEnableAutomaticChecks": True, "SUAutomaticallyUpdate": False,
                "SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True,
                "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True}}
    if any(info.get(key) != value for key, value in expected.items()):
        raise ValueError("unexpected isolated update configuration")


def build(work, arm, run, feed, recovery, snapshot=False):
    scheme = "Plainsong" if recovery else "PerformanceTests"
    enabled = "YES" if arm == "B" else "NO"
    conditions = "DEBUG" if recovery else "PLAINSONG_UPDATE_VALIDATION"
    command = ["xcodebuild", "-project", work / "source/Plainsong.xcodeproj", "-scheme", scheme,
               "-configuration", "Release", "-destination", DESTINATION, "-jobs", "2",
               "-derivedDataPath", work / "derived", "-onlyUsePackageVersionsFromResolvedFile",
               "ONLY_ACTIVE_ARCH=YES", "ENABLE_TESTABILITY=YES", "DEBUG_INFORMATION_FORMAT=dwarf",
               "COMPILER_INDEX_STORE_ENABLE=NO",
               f"SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) {conditions}",
               f"PLAINSONG_UPDATES_ENABLED={enabled}", "CURRENT_PROJECT_VERSION=99999"]
    if recovery:
        command.append("-only-testing:PlainsongTests")
    command.append("build-for-testing")
    name = "recovery" if recovery else arm
    with (work / f"build-{name}.log").open("w") as log:
        subprocess.run(command, cwd=work / "source", stdout=log, stderr=subprocess.STDOUT, check=True)
    products = work / "derived/Build/Products"
    if snapshot:
        subprocess.run(["ditto", products, work / arm], check=True)
        products = work / arm
    return validated_plan(products, scheme, arm, run, feed)


def validated_plan(products, scheme, arm, run, feed):
    info = plistlib.loads((products / "Release/Plainsong.app/Contents/Info.plist").read_bytes())
    validate_feed(info, feed, run)
    identifier = f"app.plainsong.editor.updategate-{run}"
    if info.get("CFBundleIdentifier") != identifier or \
            info.get("PLAINSONG_UPDATES_ENABLED") != ("YES" if arm == "B" else "NO"):
        raise ValueError(f"wrong host for {arm}")
    plan, = products.glob(f"{scheme}*.xctestrun")
    target = "PlainsongTests" if scheme == "Plainsong" else "PerformanceTests"
    tests = plistlib.loads(plan.read_bytes())
    host = tests.get(target, {})
    if set(tests) - {"__xctestrun_metadata__"} != {target} or \
            host.get("TestHostBundleIdentifier") != identifier or \
            host.get("TestHostPath") != "__TESTROOT__/Release/Plainsong.app" or \
            host.get("TestBundlePath") != f"__TESTHOST__/Contents/PlugIns/{target}.xctest":
        raise ValueError(f"unexpected test host in {plan}")
    return plan


def reuse_products(directory):
    original = directory.resolve()
    if original.parent != (ROOT / "build").resolve() or not original.name.startswith("update-validation-"):
        raise ValueError("expected an original update validation directory under build/")
    metadata = json.loads((original / "run.json").read_text())
    if metadata.get("configuration") != "Release" or metadata.get("destination") != DESTINATION:
        raise ValueError("expected Release products for this Mac")
    feed = metadata.get("feed", "")
    url = urlsplit(feed)
    run = str(uuid.UUID(url.path.lstrip("/").partition("/")[0]))
    plans = {arm: validated_plan(original / folder, "PerformanceTests", arm, run, feed)
             for arm, folder in (("A", "A"), ("B", "derived/Build/Products"))}
    return original, metadata, plans, run, url.port


def hosted(plan, prefix, workload, variables):
    command = ["xcodebuild", "-xctestrun", plan, "-destination", DESTINATION,
               "-jobs", "2", "-derivedDataPath", prefix.parent / "derived",
               "-collect-test-diagnostics", "never",
               "-parallel-testing-enabled", "NO", "-resultBundlePath", f"{prefix}.xcresult",
               "-only-testing:" + TESTS[workload], "test-without-building"]
    environment = {name: value for name, value in os.environ.items() if not name.startswith("TEST_RUNNER_")}
    environment.update({"TEST_RUNNER_PLAINSONG_" + name: value for name, value in variables.items()})
    environment.update(TEST_RUNNER_CI="false", TEST_RUNNER_GITHUB_ACTIONS="false")
    with prefix.with_suffix(".log").open("w") as log:
        subprocess.run(command, cwd=prefix.parent, stdout=log, stderr=subprocess.STDOUT,
                       env=environment, timeout=180, check=True)
    return prefix.with_suffix(".log").read_text()


def recover(work, plan, run):
    logs = [hosted(plan, work / phase, "recovery", {"RECOVERY_PHASE": phase, "RECOVERY_RUN": run})
            for phase in ("prepare", "relaunch")]
    result = recovery_evidence(*logs)
    save(work / "recovery.json", result)
    print(f"Hosted recovery matched across processes. {result}", flush=True)


def probe(work, plan, run, server, path, pair, workload, arm):
    prefix = work / f"{pair}-{workload}-{arm}"
    print(f"Running {prefix.name}", flush=True)
    load = os.getloadavg()
    requests = []
    exit_code = 0
    try:
        with server.observe() as requests:
            try:
                log = hosted(plan, prefix, workload, {"UPDATE_ARM": arm, "UPDATE_RUN": run})
            except subprocess.CalledProcessError as error:
                if workload == "smoke" or error.returncode != 65:
                    raise
                exit_code = error.returncode
                log = prefix.with_suffix(".log").read_text()
    finally:
        save(prefix.with_suffix(".requests.json"), requests)
    result = observation(log, requests, arm, workload, path)
    metrics = result["metrics"]
    breaches = [name for name, value in metrics.items() if
                (name.endswith("_ms") and value >= 16) or (name == "host_rss_mib" and value >= 400)]
    result.update(pair=pair, load=load, xcodebuild_exit=exit_code, breaches=breaches)
    save(prefix.with_suffix(".json"), result)
    if exit_code and not breaches:
        raise ValueError(f"{prefix.name} failed outside the performance budgets. Inspect {prefix}.log")
    return result


def smoke(work, plans, run, server, path):
    for arm in "AB":
        probe(work, plans[arm], run, server, path, 0, "smoke", arm)
    print("Updater smoke test passed. A made no request, B held its Sparkle request open.", flush=True)


def measure(work, plans, run, server, path, pairs):
    samples = []
    failures = []
    for pair in range(pairs + 1):
        for workload in ("typing", "memory"):
            for arm in order(pair):
                result = probe(work, plans[arm], run, server, path, pair, workload, arm)
                if result["breaches"]:
                    failures.append(f"{pair}-{workload}-{arm}: {', '.join(result['breaches'])}")
                if pair:
                    samples.append(result)
        if pair:
            metrics = summary(samples, pair)
            save(work / "summary.json", {"pairs": pair, "requested_pairs": pairs, "metrics": metrics,
                                         "samples": samples, "failures": failures})
            print(f"Recorded {pair}/{pairs} pairs. Budget failures: {len(failures)}", flush=True)
    print(json.dumps(metrics, indent=2))
    if failures:
        raise ValueError("Performance budget exceeded. " + ", ".join(failures))


def run_probes(args, work, plans, run, server):
    path = f"/{run}/appcast.xml"
    smoke(work, plans, run, server, path)
    if args.gate != "smoke":
        measure(work, plans, run, server, path, args.pairs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("gate", choices=["recovery", "smoke", "performance", "both"])
    parser.add_argument("--pairs", type=int, default=20, help="measured AB/BA pairs, excluding warm-up")
    parser.add_argument("--prepare-only", action="store_true", help="generate the isolated project without building")
    parser.add_argument("--reuse-products", type=Path, help="repeat smoke or performance with existing A/B products")
    args = parser.parse_args()
    if args.pairs < 1:
        parser.error("--pairs must be positive")
    if args.reuse_products:
        if args.prepare_only or args.gate not in ("smoke", "performance"):
            parser.error("--reuse-products requires smoke or performance without --prepare-only")
        original, metadata, plans, run, port = reuse_products(args.reuse_products)
        try:
            listener = FeedServer(("127.0.0.1", port), HeldRequest)
        except OSError as error:
            raise OSError(f"Cannot bind the saved loopback port {port}. "
                          f"Free it or rebuild without --reuse-products. {error}") from error
        with listener as server:
            work = Path(tempfile.mkdtemp(prefix="repeat-", dir=original))
            print(f"Update validation evidence in {work}", flush=True)
            save(work / "run.json", {**metadata, "repeat": {"gate": args.gate, "pairs": args.pairs}})
            run_probes(args, work, plans, run, server)
        return

    (ROOT / "build").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="update-validation-", dir=ROOT / "build"))
    print(f"Update validation evidence in {work}", flush=True)
    run = str(uuid.uuid4())
    with FeedServer(("127.0.0.1", 0), HeldRequest) as server:
        feed = f"http://localhost:{server.server_port}/{run}/appcast.xml"
        project(work / "source", run, feed)
        save(work / "run.json", {"revision": git("rev-parse", "HEAD"), "changes": git("status", "--short"),
                                 "platform": platform.platform(), "destination": DESTINATION, "feed": feed,
                                 "configuration": "Release", "options": vars(args)})
        if args.prepare_only:
            return
        if args.gate in ("recovery", "both"):
            recover(work, build(work, "A", run, feed, True), run)
        if args.gate == "recovery":
            return
        plans = {"A": build(work, "A", run, feed, False, snapshot=True),
                 "B": build(work, "B", run, feed, False)}
        run_probes(args, work, plans, run, server)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Update validation failed. {error}")
