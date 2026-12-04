"""Build the macOS packages in one Xcode workspace and run their original test targets."""

import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
OUTPUT = Path(os.environ.get("PACKAGE_TEST_OUTPUT", ROOT / "build/ci-packages")).resolve()
WORKSPACE = OUTPUT / "Packages.xcworkspace"
DERIVED = OUTPUT / "DerivedData"
PRODUCTS = DERIVED / "Build/Products"
DESTINATION = f"platform=macOS,arch={platform.machine()}"
SCHEME = "AllPackages"
TEST_ENVIRONMENT_KEYS = (
    "CI", "GITHUB_ACTIONS", "SYNTAX_CAPTURE_BASELINE",
    "PLAINSONG_RUN_ACTUAL_IME",
    "PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE",
    "PLAINSONG_RUN_GUTTER_PROBE", "PLAINSONG_GUTTER_PROBE_ROUNDS", "PLAINSONG_GUTTER_PROBE_POSITION",
    "PLAINSONG_RUN_HIGHLIGHT_CONTENTION_PROBE",
    "PLAINSONG_RUN_PREVIEW_DISPATCH_PROBE",
    "PLAINSONG_RUN_PREVIEW_FOOTPRINT_PROBE",
    "PLAINSONG_RUN_WYSIWYG_CLICK_PROBE", "PLAINSONG_WYSIWYG_CLICK_PROBE_ROUNDS",
)


def write_if_changed(path, contents):
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.exists() or path.read_bytes() != contents:
        path.write_bytes(contents)


def add_build_entry(entries, relative, name, buildable_name):
    entry = ET.SubElement(entries, "BuildActionEntry", buildForTesting="YES", buildForRunning="NO",
                          buildForProfiling="NO", buildForAnalyzing="NO", buildForArchiving="NO")
    return ET.SubElement(entry, "BuildableReference", BuildableIdentifier="primary", BlueprintIdentifier=name,
                         BuildableName=buildable_name, BlueprintName=name, ReferencedContainer=f"container:{relative}")


def prepare(packages):
    workspace = ET.Element("Workspace", version="1.0")
    scheme = ET.Element("Scheme", version="1.7")
    build_action = ET.SubElement(scheme, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entries = ET.SubElement(build_action, "BuildActionEntries")
    tests = ET.SubElement(ET.SubElement(scheme, "TestAction", buildConfiguration="Debug"), "Testables")
    inventory = {}
    shadowed_targets = []
    owners = set()
    pins = {}
    for package in packages:
        directory = ROOT / "Packages" / package
        relative = os.path.relpath(directory, OUTPUT)
        ET.SubElement(workspace, "FileRef", location=f"group:{relative}")
        manifest = json.loads(subprocess.check_output(["swift", "package", "--package-path", directory, "dump-package"]))
        test_targets = [target["name"] for target in manifest["targets"] if target["type"] == "test"]
        if not test_targets or owners.intersection(test_targets):
            raise ValueError(f"Missing or ambiguous test targets for {package}: {test_targets}")
        inventory[package] = test_targets
        owners.update(test_targets)
        product_names = {product["name"] for product in manifest["products"]}
        product_targets = set()
        for product in manifest["products"]:
            add_build_entry(entries, relative, product["name"], product["name"])
            product_targets.update(product["targets"])
        for target in manifest["targets"]:
            name = target["name"]
            if target["type"] in ("regular", "executable") and name not in product_targets:
                if name in product_names:
                    shadowed_targets.append((package, name))
                else:
                    add_build_entry(entries, relative, name, name)
        for name in test_targets:
            reference = add_build_entry(entries, relative, name, f"{name}.xctest")
            test = ET.SubElement(tests, "TestableReference", skipped="NO")
            ET.SubElement(test, "BuildableReference", reference.attrib)
        lock = directory / "Package.resolved"
        package_pins = json.loads(lock.read_bytes())["pins"] if lock.exists() else []
        for pin in package_pins:
            if pins.setdefault(pin["identity"], pin) != pin:
                raise ValueError(f"Package pins disagree on {pin['identity']}")

    write_if_changed(WORKSPACE / "contents.xcworkspacedata", ET.tostring(workspace))
    shared = WORKSPACE / "xcshareddata"
    write_if_changed(shared / "xcschemes" / f"{SCHEME}.xcscheme", ET.tostring(scheme))
    write_if_changed(shared / "swiftpm/Package.resolved", json.dumps({"version": 2, "pins": list(pins.values())}).encode())
    return inventory, shadowed_targets


def build(packages):
    inventory, shadowed_targets = prepare(packages)
    for package, name in shadowed_targets:
        subprocess.run(["swift", "build", "--package-path", ROOT / "Packages" / package,
                        "--scratch-path", OUTPUT / "swiftpm" / package, "--force-resolved-versions",
                        "--target", name], check=True)
    subprocess.run(["xcodebuild", "-workspace", WORKSPACE, "-scheme", SCHEME, "-destination", DESTINATION,
                    "-derivedDataPath", DERIVED, "-onlyUsePackageVersionsFromResolvedFile",
                    "COMPILER_INDEX_STORE_ENABLE=NO", "build-for-testing"], check=True)
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-version"], text=True).strip()
    plans = [PRODUCTS / f"{SCHEME}_macosx{sdk}{suffix}.xctestrun" for suffix in (f"-{platform.machine()}", "")]
    matches = [path for path in plans if path.is_file()]
    if len(matches) != 1:
        raise ValueError(f"Expected one test plan for macOS {sdk} {platform.machine()}, found {matches}")
    plan = matches[0]
    targets = [target for names in inventory.values() for target in names]
    subprocess.run([sys.executable, ROOT / "Scripts/check-xctestrun-bundles.py", plan, *targets], check=True)
    for target in targets:
        if not (PRODUCTS / "Debug" / f"{target}.xctest/Contents/MacOS" / target).is_file():
            raise ValueError(f"Missing test binary for {target}")
    write_if_changed(OUTPUT / "inventory.json", json.dumps({"plan": str(plan), "packages": inventory}).encode())


def test(package, case=None):
    inventory = json.loads((OUTPUT / "inventory.json").read_bytes())
    targets = inventory["packages"][package]
    selection = [f"-only-testing:{target}" + (f"/{case}" if case else "") for target in targets]
    env = os.environ.copy()
    for key in TEST_ENVIRONMENT_KEYS:
        if key in env:
            env[f"TEST_RUNNER_{key}"] = env[key]
    subprocess.run(["xcodebuild", "-xctestrun", inventory["plan"], "-destination", DESTINATION,
                    "-derivedDataPath", OUTPUT / "runs" / package, "-parallel-testing-enabled", "NO",
                    *selection, "test-without-building"], env=env, check=True)


if __name__ == "__main__":
    if sys.argv[1] == "build":
        build(sys.argv[2:])
    elif sys.argv[1] == "test":
        test(*sys.argv[2:])
    else:
        sys.exit("Expected build or test")
