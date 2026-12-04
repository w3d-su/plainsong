import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET


SCRIPT = Path(__file__).resolve().parents[1] / "package-workspace.py"
spec = importlib.util.spec_from_file_location("package_workspace", SCRIPT)
workspace = importlib.util.module_from_spec(spec)
spec.loader.exec_module(workspace)


class PackageWorkspaceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.output = self.root / "generated"
        self.workspace = self.output / "Packages.xcworkspace"
        paths = patch.multiple(workspace, ROOT=self.root, OUTPUT=self.output, WORKSPACE=self.workspace)
        paths.start()
        self.addCleanup(paths.stop)

    def prepare(self, manifests, products=None):
        def dump(command):
            package = command[-2].name
            return json.dumps({"targets": manifests[package], "products": (products or {}).get(package, [])}).encode()

        with patch.object(workspace.subprocess, "check_output", side_effect=dump):
            inventory, shadowed_targets = workspace.prepare(list(manifests))
            self.assertEqual(shadowed_targets, [])
            return inventory

    def test_new_test_targets_are_built_and_enabled_in_their_own_package(self):
        inventory = self.prepare({"Kit": [{"type": "regular", "name": "Kit"}, {"type": "test", "name": "Unit"},
                                          {"type": "test", "name": "Integration"}]})
        self.assertEqual(inventory, {"Kit": ["Unit", "Integration"]})
        scheme = ET.parse(self.workspace / "xcshareddata/xcschemes/AllPackages.xcscheme")
        expected = {("Unit", "container:../Packages/Kit"), ("Integration", "container:../Packages/Kit")}
        for selector, references in (
            ("BuildAction//BuildActionEntry[@buildForTesting='YES']", expected | {("Kit", "container:../Packages/Kit")}),
            ("TestAction//TestableReference[@skipped='NO']", expected),
        ):
            actual = {(node.attrib["BlueprintName"], node.attrib["ReferencedContainer"])
                      for node in scheme.findall(f"{selector}/BuildableReference")}
            self.assertEqual(actual, references)

    def test_product_without_a_test_dependency_is_built_but_excluded_from_test_selection(self):
        targets = [{"type": "regular", "name": "Used"}, {"type": "regular", "name": "Independent"},
                   {"type": "test", "name": "Unit", "dependencies": ["Used"]}]
        products = [{"name": "Used", "targets": ["Used"]}, {"name": "ExtraProduct", "targets": ["Used", "Independent"]}]
        inventory = self.prepare({"Kit": targets}, {"Kit": products})
        self.assertEqual(inventory, {"Kit": ["Unit"]})
        scheme = ET.parse(self.workspace / "xcshareddata/xcschemes/AllPackages.xcscheme")
        builds = scheme.findall("BuildAction//BuildActionEntry[@buildForTesting='YES']/BuildableReference")
        self.assertEqual({(node.get("BlueprintIdentifier"), node.get("ReferencedContainer")) for node in builds},
                         {(name, "container:../Packages/Kit") for name in ("Used", "ExtraProduct", "Unit")})
        tests = scheme.findall("TestAction//TestableReference/BuildableReference")
        self.assertEqual([node.get("BlueprintIdentifier") for node in tests], ["Unit"])

    def test_runner_forwards_only_configured_test_controls_and_preserves_values(self):
        self.output.mkdir()
        (self.output / "inventory.json").write_text(json.dumps({"plan": "plan", "packages": {"Kit": ["Unit"]}}))
        settings = {
            "CI": "true", "GITHUB_ACTIONS": "true", "SYNTAX_CAPTURE_BASELINE": "1",
            "PLAINSONG_RUN_ACTUAL_IME": "1", "PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE": "1",
            "PLAINSONG_RUN_GUTTER_PROBE": "1", "PLAINSONG_GUTTER_PROBE_POSITION": "0.75", "PLAINSONG_GUTTER_PROBE_ROUNDS": "1",
            "PLAINSONG_RUN_HIGHLIGHT_CONTENTION_PROBE": "1", "PLAINSONG_RUN_PREVIEW_DISPATCH_PROBE": "0",
            "PLAINSONG_RUN_PREVIEW_FOOTPRINT_PROBE": "1", "PLAINSONG_RUN_WYSIWYG_CLICK_PROBE": "1",
            "PLAINSONG_WYSIWYG_CLICK_PROBE_ROUNDS": "7",
        }
        for supplied in ({}, settings):
            env = {**supplied, "PLAINSONG_RELEASE_TAG": "v1"}
            with self.subTest(supplied=supplied), patch.dict(os.environ, env, clear=True):
                with patch.object(workspace.subprocess, "run") as run:
                    workspace.test("Kit")
                expected = {f"TEST_RUNNER_{key}": value for key, value in supplied.items()}
                self.assertEqual(run.call_args.kwargs["env"], {**env, **expected})

    def test_missing_or_ambiguous_test_targets_fail(self):
        target = {"type": "test", "name": "Unit"}
        for manifests in ({"A": []}, {"A": [target], "B": [target]}):
            with self.subTest(manifests=manifests), self.assertRaises(ValueError):
                self.prepare(manifests)

    def test_conflicting_dependency_revisions_fail(self):
        manifests = {}
        for package in ("A", "B"):
            directory = self.root / "Packages" / package
            directory.mkdir(parents=True)
            pin = {"identity": "dependency", "state": {"revision": package}}
            (directory / "Package.resolved").write_text(json.dumps({"pins": [pin]}))
            manifests[package] = [{"type": "test", "name": f"{package}Tests"}]
        with self.assertRaisesRegex(ValueError, "Package pins disagree"):
            self.prepare(manifests)
