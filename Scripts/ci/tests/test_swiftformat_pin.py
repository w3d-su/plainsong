"""Exercise overlapping SwiftFormat installations without downloading a release."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile


class SwiftFormatPinTests(unittest.TestCase):
    def test_stale_cached_binary_is_replaced(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            shutil.copyfile(Path(__file__).resolve().parents[3] / "Makefile", root / "Makefile")
            archive = root / "release.zip"
            with zipfile.ZipFile(archive, "w") as release:
                release.writestr("swiftformat", "#!/bin/sh\necho test-version\n")
            cached = root / ".tools" / "swiftformat-test-version"
            cached.parent.mkdir()
            cached.write_text("#!/bin/sh\necho stale-version\n")
            cached.chmod(0o755)
            curl = root / "curl"
            curl.write_text(
                "#!/bin/sh\n"
                "set -eu\n"
                'while [ "$1" != -o ]; do shift; done\n'
                'cp release.zip "$2"\n'
            )
            curl.chmod(0o755)
            uname = root / "uname"
            uname.write_text("#!/bin/sh\necho Darwin\n")
            uname.chmod(0o755)

            result = subprocess.run(
                ["make", "swiftformat-pin", "SWIFTFORMAT_VERSION=test-version",
                 "SWIFTFORMAT_MACOS_ZIP_SHA256=" + hashlib.sha256(archive.read_bytes()).hexdigest()],
                cwd=root, env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}"},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(subprocess.check_output([cached, "--version"], text=True).strip(), "test-version")

    def test_second_install_can_finish_while_first_download_is_pending(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            shutil.copyfile(Path(__file__).resolve().parents[3] / "Makefile", root / "Makefile")
            archive = root / "release.zip"
            with zipfile.ZipFile(archive, "w") as release:
                release.writestr("swiftformat", "#!/bin/sh\necho test-version\n")
            curl = root / "curl"
            curl.write_text(
                "#!/bin/sh\n"
                "set -eu\n"
                'while [ "$1" != -o ]; do shift; done\n'
                'cp release.zip "$2"\n'
                'if [ -z "${NESTED_INSTALL:-}" ]; then NESTED_INSTALL=1 make swiftformat-pin; fi\n'
            )
            curl.chmod(0o755)
            uname = root / "uname"
            uname.write_text("#!/bin/sh\necho Darwin\n")
            uname.chmod(0o755)

            result = subprocess.run(
                ["make", "swiftformat-pin", "SWIFTFORMAT_VERSION=test-version",
                 "SWIFTFORMAT_MACOS_ZIP_SHA256=" + hashlib.sha256(archive.read_bytes()).hexdigest()],
                cwd=root, env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}"},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stdout.count("ready at"), 2)
            binary = root / ".tools" / "swiftformat-test-version"
            self.assertEqual(list(binary.parent.iterdir()), [binary])
            self.assertEqual(subprocess.check_output([binary, "--version"], text=True).strip(), "test-version")
