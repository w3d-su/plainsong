"""Check the embedded renderer's launch policy and signature on every shipped architecture."""

import argparse
from pathlib import Path
import plistlib
import re
import subprocess
from xml.parsers.expat import ExpatError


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


def read(command, stderr=subprocess.PIPE):
    """Run one inspection tool. A file it cannot read is a finding, not a crash."""
    try:
        return subprocess.check_output(command, stderr=stderr)
    except subprocess.CalledProcessError as error:
        lines = (error.stderr or error.output or b"").decode(errors="replace").splitlines()
        reason = lines[-1] if lines else f"exit status {error.returncode}"
        raise ValueError(f"{command[0]} failed: {reason}") from error


def read_plist(data, name):
    # codesign and otool succeed with no output when the executable has none.
    if not data.strip():
        raise ValueError(f"no {name} in PDF renderer")
    try:
        return plistlib.loads(data)
    except (ValueError, ExpatError) as error:
        raise ValueError(f"unreadable {name} in PDF renderer") from error


def verify_architecture(renderer, arch, developer_id):
    # The helper is a command-line executable. Inspect its own __info_plist
    # section, independently of the enclosing app's foreground policy.
    verify_launch_policy(read_plist(read(["otool", "-arch", arch, "-X", "-P", renderer]), "Info.plist"))
    display = ["codesign", "-d", "--arch", arch]
    details = read([*display, "-vvv", renderer], stderr=subprocess.STDOUT).decode()
    rights = read_plist(read([*display, "--entitlements", "-", "--xml", renderer]), "entitlements")
    verify_slice(details, rights, developer_id)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("renderer", type=Path)
    parser.add_argument("--developer-id", action="store_true")
    args = parser.parse_args()
    try:
        architectures = read(["lipo", "-archs", args.renderer]).decode().split()
    except ValueError as error:
        raise SystemExit(f"error: {error}") from error
    if not architectures:
        raise SystemExit("error: no PDF renderer architectures")
    for arch in architectures:
        try:
            verify_architecture(args.renderer, arch, args.developer_id)
        except ValueError as error:
            raise SystemExit(f"error: {arch}: {error}") from error


if __name__ == "__main__":
    main()
