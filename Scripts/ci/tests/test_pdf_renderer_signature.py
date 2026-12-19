"""Distribution signatures must keep the one-use renderer sandboxed."""

from pathlib import Path
import runpy
import subprocess
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[3]
VERIFY = runpy.run_path(str(ROOT / "Scripts/verify-pdf-renderer.py"))["verify_slice"]
RIGHTS = {"com.apple.security.app-sandbox": True, "com.apple.security.inherit": True}
IDENTIFIER = "Identifier=app.plainsong.editor.PDFRenderer"
DEVELOPER_ID = [
    IDENTIFIER,
    "CodeDirectory v=20500 size=19084 flags=0x10000(runtime) hashes=590+7 location=embedded",
    "Authority=Developer ID Application: Fixture",
    "Timestamp=Dec 16, 2026 at 2:15:00 AM",
]


class RendererSignatureTests(unittest.TestCase):
    def test_local_signature_still_requires_the_exact_identifier_and_entitlements(self):
        VERIFY(IDENTIFIER, RIGHTS, False)
        for identifier, rights in [
            (IDENTIFIER + ".other", RIGHTS),
            (IDENTIFIER, {"com.apple.security.app-sandbox": True}),
            (IDENTIFIER, {**RIGHTS, "com.apple.security.inherit": 1}),
            (IDENTIFIER, {**RIGHTS, "com.apple.security.network.client": True}),
        ]:
            with self.assertRaises(ValueError):
                VERIFY(identifier, rights, False)

    def test_distribution_verifies_each_signing_attribute(self):
        VERIFY("\n".join(DEVELOPER_ID), RIGHTS, True)
        for line in DEVELOPER_ID:
            with self.subTest(missing=line), self.assertRaises(ValueError):
                VERIFY("\n".join(item for item in DEVELOPER_ID if item != line), RIGHTS, True)
        with self.assertRaises(ValueError):
            VERIFY("\n".join(DEVELOPER_ID).replace("(runtime)", "(adhoc)"), RIGHTS, True)

    def test_xctest_repair_preserves_development_identity_and_skips_distribution(self):
        # Exercise the XcodeGen phase without requiring a certificate on the runner.
        phase = (ROOT / "project.yml").read_text().split("Remove XCTest-only exceptions", 1)[1]
        script = textwrap.dedent(phase.split("script: |", 1)[1].split("\n    settings:", 1)[0])
        stub = """
        fixture_codesign() {
            case "$1" in
                -dvv) echo "Signature=$CURRENT" >&2 ;;
                -d) echo "<string>$RIGHT</string>" ;;
                --force|--verify) echo "$*" ;;
                *) exit 99 ;;
            esac
        }
        """
        command = stub + script.replace("/usr/bin/codesign", "fixture_codesign")
        defaults = dict(SCRIPT_INPUT_FILE_0="helper", SCRIPT_INPUT_FILE_1="renderer.entitlements",
                        PLAINSONG_STRIP_SHIPPED_BINARY="NO", ENABLE_HARDENED_RUNTIME="NO",
                        CURRENT="team", RIGHT="com.apple.testmanagerd")
        for identity, name, overrides, repair in [
            ("-", "", {"CURRENT": "adhoc"}, True),
            ("-", "", {}, False),
            ("abc", "Apple Development: Test", {}, True),
            ("abc", "Mac Developer: Test", {}, True),
            ("abc", "Developer ID Application: Test", {}, False),
            ("abc", "Apple Distribution: Test", {}, False),
            ("abc", "Apple Development: Test", {"PLAINSONG_STRIP_SHIPPED_BINARY": "YES"}, False),
            ("abc", "Apple Development: Test", {"ENABLE_HARDENED_RUNTIME": "YES"}, False),
            ("abc", "Apple Development: Test", {"RIGHT": "unrelated"}, False),
            ("", "Apple Development: Test", {}, False),
        ]:
            with self.subTest(identity=identity, name=name, overrides=overrides):
                env = dict(defaults, EXPANDED_CODE_SIGN_IDENTITY=identity, EXPANDED_CODE_SIGN_IDENTITY_NAME=name)
                result = subprocess.run(["/bin/sh", "-c", command], env={**env, **overrides},
                                        text=True, capture_output=True, check=True)
                expected = [f"--force --sign {identity} --preserve-metadata=identifier "
                            "--entitlements renderer.entitlements helper", "--verify --strict helper"]
                self.assertEqual(result.stdout.splitlines(), expected if repair else [])
