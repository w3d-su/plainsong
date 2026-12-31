import importlib.util
from pathlib import Path
import unittest


spec = importlib.util.spec_from_file_location("change_contracts", Path(__file__).resolve().parents[1] / "change_contracts.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


def errors(before, after):
    paths = before.keys() | after.keys()
    return policy.violations(lambda path: before.get(path, ""), lambda path: after.get(path, ""),
                             after.keys() - before.keys(), {p for p in paths if before.get(p) != after.get(p)})


class ChangeContractsTests(unittest.TestCase):
    def test_bridge_change_requires_the_committed_preview_bundle(self):
        bundle = policy.PREVIEW_BUNDLE
        before = {policy.SWIFT: "public static let protocolVersion = 8\n",
                  policy.TYPESCRIPT: "export const PROTOCOL_VERSION = 8;\n",
                  bundle: "bundle-v8"}
        after = {**before,
                 policy.SWIFT: "public static let protocolVersion = 9\n",
                 policy.TYPESCRIPT: "export const PROTOCOL_VERSION = 9;\n"}
        self.assertTrue(errors(before, after))
        after[bundle] = "bundle-v9"
        self.assertFalse(errors(before, after))

    def test_typescript_payload_change_requires_swift_mirror_and_version_bump(self):
        before = {policy.SWIFT: "public static let protocolVersion = 8\nlet topVisibleLine: Int",
                  policy.TYPESCRIPT: "export const PROTOCOL_VERSION = 8;\ninterface Scroll {topVisibleLine: number}",
                  policy.PREVIEW_BUNDLE: "bundle-v8"}
        after = {**before, policy.TYPESCRIPT: before[policy.TYPESCRIPT].replace("topVisibleLine", "firstVisibleLine")}
        self.assertTrue(errors(before, after))
        self.assertTrue(errors(before, {key: value.replace("8", "9") for key, value in after.items()}))
        after[policy.SWIFT] = before[policy.SWIFT].replace("topVisibleLine", "firstVisibleLine")
        self.assertTrue(errors(before, after))
        self.assertFalse(errors(before, {key: value.replace("8", "9") for key, value in after.items()}))

    def test_typescript_transport_body_change_preserves_the_protocol(self):
        before = {policy.SWIFT: "public static let protocolVersion = 8\n",
                  policy.TYPESCRIPT: "export const PROTOCOL_VERSION = 8;\n"
                  "export function postBridgeMessage(message: BridgeMessage): void {\n  send(message);\n}\n",
                  policy.PREVIEW_BUNDLE: "bundle-v8"}
        after = {**before, policy.TYPESCRIPT: before[policy.TYPESCRIPT].replace("send(message)", "post(message)")}
        self.assertTrue(errors(before, after))
        after[policy.PREVIEW_BUNDLE] = "bundle-v8-transport"
        self.assertFalse(errors(before, after))
        after[policy.TYPESCRIPT] += "export interface NewPayload {line: number}\n"
        self.assertTrue(errors(before, after))

    def test_bridge_requires_both_endpoints_and_monotonic_version(self):
        before = {policy.SWIFT: "public static let protocolVersion = 8\n",
                  policy.TYPESCRIPT: "export const PROTOCOL_VERSION = 8;\n",
                  policy.PREVIEW_BUNDLE: "bundle-v8"}
        self.assertTrue(errors(before, {**before, policy.SWIFT: before[policy.SWIFT] + "enum Change {}"}))
        after = {key: text.replace("8", "9") for key, text in before.items()}
        self.assertFalse(errors(before, after))
        self.assertTrue(errors(before, {**after, policy.TYPESCRIPT: before[policy.TYPESCRIPT]}))

    def test_existing_dependencies_and_changes_without_new_entries(self):
        before = {"preview-src/package.json": '{"devDependencies":{"vitest":"1"}}'}
        self.assertFalse(errors(before, {"preview-src/package.json": '{"devDependencies":{"vitest":"2"}}'}))
        after = {**before, "Packages/EditorKit/Package.resolved": '{"pins":[{"identity":"new-lib"}]}'}
        self.assertTrue(errors(before, after))
        self.assertFalse(errors(before, {**after, "docs/decisions/2026-01-01-new-lib.md": "# Why"}))
        manifest = '    .package(\n        url: "https://example.org/lib.git", exact: "1")'
        self.assertTrue(errors({}, {"Packages/Core/Package.swift": manifest}))
        self.assertFalse(errors({"Packages/Core/Package.swift": manifest},
                                {"Packages/Core/Package.swift": manifest.replace('"1"', '"2"')}))

    def test_project_manifest_package_additions_require_a_decision_record(self):
        manifest = ("name: Plainsong\n"
                    "packages:\n"
                    "  ExistingPackage:\n"
                    "    path: Packages/ExistingPackage\n"
                    "targets:\n")
        changed = manifest.replace("targets:", "  NewPackage:\n"
                                   "    path: Packages/NewPackage\n"
                                   "targets:")
        self.assertTrue(errors({"project.yml": manifest}, {"project.yml": changed}))
        self.assertFalse(errors({"project.yml": manifest},
                                {"project.yml": changed,
                                 "docs/decisions/2026-12-29-new-package.md": "# Why"}))
        renamed_configuration = manifest.replace("Packages/ExistingPackage", "Packages/ExistingPackageCopy")
        self.assertFalse(errors({"project.yml": manifest}, {"project.yml": renamed_configuration}))

    def test_export_payload_requires_mirror_and_bump_even_with_unchanged_envelope(self):
        payload = "Packages/PreviewKit/Sources/PreviewKit/ExportBridgeMessages.swift"
        before = {policy.SWIFT: "public static let protocolVersion = 8\n",
                  policy.TYPESCRIPT: "export const PROTOCOL_VERSION = 8;\n", payload: "let html: String",
                  policy.PREVIEW_BUNDLE: "bundle-v8"}
        modified = {**before, payload: "let body: String"}
        self.assertTrue(errors(before, modified))
        mirrored = {**modified, policy.TYPESCRIPT: before[policy.TYPESCRIPT] + "interface Export {body: string}\n"}
        self.assertTrue(errors(before, mirrored))
        self.assertFalse(errors(before, {key: value.replace("8", "9") for key, value in mirrored.items()}))

    def test_archives_and_generated_projects(self):
        for path, text in [("docs/decision-log.md", "| 2026-01-01 | new |"),
                           ("docs/perf-log.md", "## New measurement"),
                           ("App.xcodeproj/project.pbxproj", "data"),
                           ("docs/perf/undated.md", "measurement")]:
            with self.subTest(path=path):
                self.assertTrue(errors({}, {path: text}))
        self.assertFalse(errors({"docs/perf-log.md": "## Results"}, {"docs/perf-log.md": "## Corrected results"}))

    def test_record_names_keep_the_dated_names_already_in_the_tree(self):
        for name in ("2026-11-28-swiftformat-0.64.7.md", "2026-11-06-gpl-3.0-or-later-license.md",
                     "2026-10-22-save-hashes-once-and-isSaving-is-not-published.md"):
            with self.subTest(name=name):
                self.assertFalse(errors({}, {"docs/decisions/" + name: "# Why"}))
        for name in ("2026-11-28-.md", "2026-11-28-trailing-.md", "2026-1-2-short-date.md", "2026-11-28-two words.md"):
            with self.subTest(name=name):
                self.assertTrue(errors({}, {"docs/perf/" + name: "measurement"}))
