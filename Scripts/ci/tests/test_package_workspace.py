import importlib.util
import json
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

    def prepare(self, manifests):
        def dump(command):
            return json.dumps({"targets": manifests[command[-2].name]}).encode()

        with patch.object(workspace.subprocess, "check_output", side_effect=dump):
            return workspace.prepare(list(manifests))

    def test_new_test_targets_are_built_and_enabled_in_their_own_package(self):
        inventory = self.prepare({"Kit": [{"type": "regular", "name": "Kit"}, {"type": "test", "name": "Unit"},
                                          {"type": "test", "name": "Integration"}]})
        self.assertEqual(inventory, {"Kit": ["Unit", "Integration"]})
        scheme = ET.parse(self.workspace / "xcshareddata/xcschemes/AllPackages.xcscheme")
        expected = {("Unit", "container:../Packages/Kit"), ("Integration", "container:../Packages/Kit")}
        for selector in ("BuildAction//BuildActionEntry[@buildForTesting='YES']",
                         "TestAction//TestableReference[@skipped='NO']"):
            actual = {(node.attrib["BlueprintName"], node.attrib["ReferencedContainer"])
                      for node in scheme.findall(f"{selector}/BuildableReference")}
            self.assertEqual(actual, expected)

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
