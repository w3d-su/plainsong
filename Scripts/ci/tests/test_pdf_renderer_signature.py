"""Distribution signatures must keep the one-use renderer sandboxed."""

from pathlib import Path
import runpy
import unittest

VERIFY = runpy.run_path(str(Path(__file__).resolve().parents[2] / "verify-pdf-renderer.py"))["verify_slice"]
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
