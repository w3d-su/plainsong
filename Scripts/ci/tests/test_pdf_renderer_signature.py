"""Distribution signatures must keep the one-use renderer sandboxed."""

from pathlib import Path
import plistlib
import runpy
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = runpy.run_path(str(ROOT / "Scripts/verify-pdf-renderer.py"))
VERIFY = SCRIPT["verify_slice"]
RIGHTS = {"com.apple.security.app-sandbox": True, "com.apple.security.inherit": True}
IDENTIFIER = "Identifier=app.plainsong.editor.PDFRenderer"
DEVELOPER_ID = [
    IDENTIFIER,
    "CodeDirectory v=20500 size=19084 flags=0x10000(runtime) hashes=590+7 location=embedded",
    "Authority=Developer ID Application: Fixture",
    "Timestamp=Dec 16, 2026 at 2:15:00 AM",
]


class RendererSignatureTests(unittest.TestCase):
    def test_every_embedded_info_plist_requires_background_only(self):
        for value in ({}, [], {"LSBackgroundOnly": False}, {"LSBackgroundOnly": 1}, {"LSBackgroundOnly": "YES"}):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "background-only"):
                SCRIPT["verify_launch_policy"](value)

        inspected = []

        def output(command, **kwargs):
            if command[0] == "lipo":
                return b"arm64 x86_64"
            if command[0] == "otool":
                self.assertEqual(command[1], "-arch")
                self.assertEqual(command[3:5], ["-X", "-P"])
                inspected.append(command[2])
                return plistlib.dumps({"LSBackgroundOnly": command[2] == "arm64"})
            self.assertEqual(command[0], "codesign")
            return plistlib.dumps(RIGHTS) if "--entitlements" in command else IDENTIFIER.encode()

        with patch.object(subprocess, "check_output", side_effect=output), \
                patch("sys.argv", ["verify-pdf-renderer.py", "helper"]), \
                self.assertRaisesRegex(SystemExit, "x86_64: .*background-only"):
            SCRIPT["main"]()
        self.assertEqual(inspected, ["arm64", "x86_64"])

    def test_unreadable_tool_output_is_reported_without_a_traceback(self):
        failure = subprocess.CalledProcessError(1, "tool", stderr=b"first\nlast\n")
        # The first codesign call merges its error text into its output.
        merged = subprocess.CalledProcessError(1, "tool", output=b"first\nlast\n")
        info = plistlib.dumps({"LSBackgroundOnly": True})
        for outputs, expected in [
            ([failure], "lipo failed: last"),
            ([b"arm64", failure], "arm64: otool failed: last"),
            ([b"arm64", b""], "arm64: no Info.plist in PDF renderer"),
            ([b"arm64", b"text"], "arm64: unreadable Info.plist in PDF renderer"),
            ([b"arm64", b"<?xml version='1.0'?><plist>"], "arm64: unreadable Info.plist in PDF renderer"),
            ([b"arm64", info, merged], "arm64: codesign failed: last"),
            ([b"arm64", info, IDENTIFIER.encode(), b""], "arm64: no entitlements in PDF renderer"),
        ]:
            with self.subTest(expected=expected), \
                    patch.object(subprocess, "check_output", side_effect=outputs), \
                    patch("sys.argv", ["verify-pdf-renderer.py", "helper"]), \
                    self.assertRaisesRegex(SystemExit, rf"\Aerror: {expected}\Z"):
                SCRIPT["main"]()

    @unittest.skipUnless(sys.platform == "darwin", "lipo, otool and codesign run on macOS")
    def test_unreadable_renderers_are_reported_without_a_traceback(self):
        """Use the real tools: each fault must name itself in one formatted line."""
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            source, info = folder / "main.c", folder / "info.plist"
            source.write_text("int main(void) { return 0; }\n")
            info.write_bytes(plistlib.dumps({"LSBackgroundOnly": True}))
            embed = [f"-Wl,-sectcreate,__TEXT,__info_plist,{info}"]
            identifier = ["-i", "app.plainsong.editor.PDFRenderer"]
            for name, flags, sign, expected in [
                ("no-info-plist", [], [], "no Info.plist"),
                ("no-entitlements", embed, identifier, "no entitlements"),
                ("unsigned", embed, None, "codesign failed: .*not signed"),
                ("not-an-executable", None, None, "lipo failed: "),
                ("missing", None, None, "lipo failed: "),
            ]:
                binary = folder / name
                if flags is not None:
                    subprocess.run(["xcrun", "clang", *flags, "-o", binary, source], check=True, capture_output=True)
                    change = ["--remove-signature"] if sign is None else ["--force", "--sign", "-", *sign]
                    subprocess.run(["codesign", *change, binary], check=True, capture_output=True)
                elif name != "missing":
                    binary.write_text("text")
                result = subprocess.run([sys.executable, ROOT / "Scripts/verify-pdf-renderer.py", binary],
                                        text=True, capture_output=True)
                with self.subTest(name=name):
                    self.assertEqual(result.returncode, 1)
                    self.assertRegex(result.stderr, rf"\Aerror: .*{expected}.*\n\Z")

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
