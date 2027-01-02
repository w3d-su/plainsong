"""Exercise Make's SwiftFormat selection without formatting files or using the network."""

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[3]
PIN = "1.2.3"


class MakeStartupTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        shutil.copyfile(ROOT / "Makefile", self.root / "Makefile")
        self.calls = self.root / "calls"
        self.binary = self.root / ".tools" / f"swiftformat-{PIN}"
        self.executable("swiftformat", 'echo "swiftformat $*" >> calls\necho "$PATH_VERSION"')
        self.executable("uname", 'echo uname >> calls\n'
                        'if [ "${1:-}" = -m ]; then echo x86_64; else echo "$KERNEL"; fi')
        self.executable("curl", 'while [ "$1" != -o ]; do shift; done\n'
                        'echo "curl ${3##*/}" >> calls\ncp release.zip "$2"')

    def executable(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
        path.chmod(0o755)

    def make(self, *goals, version=PIN, kernel="Darwin", success=True):
        # Do not inherit jobserver flags or command-line overrides from test-ci-tooling.
        env = {"PATH": f"{self.root}{os.pathsep}{os.environ['PATH']}",
               "PATH_VERSION": version, "KERNEL": kernel}
        self.calls.write_text("")
        result = subprocess.run(
            ["make", "--no-print-directory", f"SWIFTFORMAT_VERSION={PIN}", *goals],
            cwd=self.root, env=env, capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stdout, self.calls.read_text().splitlines()

    def test_non_format_goals_and_recursive_package_steps_do_not_probe(self):
        output, calls = self.make("-n", "test-plan", "test-changed", "test-watch",
                                  "build", "test", "test-packages-lane-preview", "swiftlint-version-check")
        # These commands are printed by recursive makes, not by the parent recipe.
        self.assertIn("Scripts/check-single-file-save-sandbox.sh", output)
        self.assertIn("cd Packages/PreviewKit && swift test --skip-build", output)
        self.assertEqual(calls, [])

    def test_direct_default_and_indirect_format_goals_probe_once(self):
        with (self.root / "Makefile").open("a") as makefile:
            makefile.write("\nindirect: lint-style\n")
        for goals in ((), ("swiftformat-pin",), ("format",), ("lint",), ("lint-style",),
                      ("indirect",), ("test-packages", "lint", "format", "swiftformat-pin")):
            with self.subTest(goals=goals):
                output, calls = self.make("-n", *goals)
                self.assertEqual(calls.count("swiftformat --version"), 1)
                if goals and goals != ("swiftformat-pin",):
                    self.assertRegex(output, r"(?m)^swiftformat App ")

    def test_mixed_goals_use_the_pinned_binary_for_an_inexact_version(self):
        output, calls = self.make("-n", "test-plan", "lint-style", "format", version=PIN + " beta")
        self.assertEqual(calls.count("swiftformat --version"), 1)
        self.assertEqual(output.count(f".tools/swiftformat-{PIN} App "), 2)

    def test_exact_version_needs_no_download(self):
        _, calls = self.make("swiftformat-pin")
        self.assertEqual(calls.count("swiftformat --version"), 1)
        self.assertFalse(any(call.startswith("curl ") for call in calls))
        self.assertFalse(self.binary.exists())

    def release(self, executable, version=PIN):
        archive = self.root / "release.zip"
        with zipfile.ZipFile(archive, "w") as release:
            release.writestr(executable, f"#!/bin/sh\necho {version}\n")
        return hashlib.sha256(archive.read_bytes()).hexdigest()

    def test_wrong_path_version_uses_the_matching_platform_archive(self):
        for kernel, executable in (("Darwin", "swiftformat"), ("Linux", "swiftformat_linux")):
            with self.subTest(kernel=kernel):
                digest = self.release(executable)
                platform = "MACOS" if kernel == "Darwin" else "LINUX"
                _, calls = self.make("swiftformat-pin", f"SWIFTFORMAT_{platform}_ZIP_SHA256={digest}",
                                     version="unmatched", kernel=kernel)
                self.assertIn(f"curl {executable}.zip", calls)
                self.assertEqual(subprocess.check_output([self.binary, "--version"], text=True).strip(), PIN)
                self.binary.unlink()

    def test_bad_digest_or_wrong_extracted_version_cannot_install(self):
        for version in (PIN, "wrong"):
            with self.subTest(version=version):
                digest = self.release("swiftformat", version)
                if version == PIN:
                    digest = "0" * 64
                _, calls = self.make("swiftformat-pin", f"SWIFTFORMAT_MACOS_ZIP_SHA256={digest}",
                                     version="unmatched", success=False)
                self.assertIn("curl swiftformat.zip", calls)
                self.assertFalse(self.binary.exists())
