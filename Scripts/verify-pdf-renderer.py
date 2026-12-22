"""Check the embedded renderer's launch policy and signature on every shipped architecture."""

import argparse
from pathlib import Path
import plistlib
import re
import subprocess


def verify_launch_policy(info):
    if not isinstance(info, dict) or info.get("LSBackgroundOnly") is not True:
        raise ValueError("expected a background-only PDF renderer")


def verify_slice(details, rights, developer_id):
    if "Identifier=app.plainsong.editor.PDFRenderer" not in details.splitlines():
        raise ValueError("unexpected PDF renderer signing identifier")
    expected = {"com.apple.security.app-sandbox", "com.apple.security.inherit"}
    if set(rights) != expected or not all(value is True for value in rights.values()):
        raise ValueError("expected only sandbox and inheritance entitlements")
    if developer_id:
        for label, pattern in [
            ("Developer ID", r"^Authority=Developer ID Application: .+"),
            ("hardened runtime", r"^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*\bruntime\b"),
            ("secure timestamp", r"^Timestamp=\S.+"),
        ]:
            if not re.search(pattern, details, re.MULTILINE):
                raise ValueError(f"missing {label} in PDF renderer signature")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("renderer", type=Path)
    parser.add_argument("--developer-id", action="store_true")
    args = parser.parse_args()
    architectures = subprocess.check_output(["lipo", "-archs", args.renderer], text=True).split()
    if not architectures:
        raise SystemExit("error: no PDF renderer architectures")
    for arch in architectures:
        # The helper is a command-line executable. Inspect its own __info_plist
        # section, independently of the enclosing app's foreground policy.
        info = subprocess.check_output(["otool", "-arch", arch, "-X", "-P", args.renderer])
        display = ["codesign", "-d", "--arch", arch]
        details = subprocess.check_output([*display, "-vvv", args.renderer], stderr=subprocess.STDOUT, text=True)
        rights = subprocess.check_output([*display, "--entitlements", "-", "--xml", args.renderer])
        try:
            verify_launch_policy(plistlib.loads(info))
            verify_slice(details, plistlib.loads(rights), args.developer_id)
        except (ValueError, plistlib.InvalidFileException) as error:
            raise SystemExit(f"error: {arch}: {error}") from error


if __name__ == "__main__":
    main()
