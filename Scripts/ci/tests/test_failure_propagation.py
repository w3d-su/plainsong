"""Regression tests for shell tooling failure propagation."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]


class SparkleLayeringFailureTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "Scripts").mkdir()
        shutil.copy(ROOT / "Scripts/check-sparkle-layering.sh", self.root / "Scripts/check-sparkle-layering.sh")
        (self.root / "project.yml").write_text(
            "packages:\n"
            "  Sparkle:\n"
            "    url: https://github.com/sparkle-project/Sparkle\n"
            "    revision: eef1a539a373c1f1a320624b1130fc5de7b2e100\n"
            "targets:\n"
            "  Plainsong:\n"
            "    dependencies:\n"
            "      - package: Sparkle\n"
        )
        (self.root / "Packages").mkdir()
        self.fake_bin = self.root / "bin"
        self.fake_bin.mkdir()

    def run_with_git_status(self, status, output=""):
        fake_git = self.fake_bin / "git"
        fake_git.write_text(f"#!/bin/sh\nprintf '%s' {output!r}\nexit {status}\n")
        fake_git.chmod(0o755)
        environment = dict(os.environ, PATH=f"{self.fake_bin}{os.pathsep}{os.environ['PATH']}")
        return subprocess.run(
            [str(self.root / "Scripts/check-sparkle-layering.sh")],
            cwd=self.root,
            env=environment,
            text=True,
            capture_output=True,
        )

    def test_git_grep_no_match_is_allowed(self):
        result = self.run_with_git_status(1)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_git_grep_match_still_fails(self):
        result = self.run_with_git_status(0, "Packages/Foo.swift:1:Sparkle\\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Packages must not reference Sparkle", result.stderr)

    def test_git_grep_operational_failure_is_not_treated_as_no_match(self):
        result = self.run_with_git_status(2, "fatal: repository is unavailable\\n")
        self.assertEqual(result.returncode, 2)
        self.assertIn("git grep failed", result.stderr)


class AppcastAttachmentCheckTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.fake_bin = self.root / "bin"
        self.fake_bin.mkdir()
        self.script = ROOT / "Scripts/make-appcast.sh"
        self.image_root = self.root / "plainsong-appcast-test.123"

    def run_check(self, hdiutil_body, hdiutil_status=0):
        fake_hdiutil = self.fake_bin / "hdiutil"
        fake_hdiutil.write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = info ]; then\n"
            f"  printf '%s' {hdiutil_body!r}\n"
            f"  exit {hdiutil_status}\n"
            "fi\n"
            "exit 99\n"
        )
        fake_hdiutil.chmod(0o755)
        environment = dict(os.environ, PATH=f"{self.fake_bin}{os.pathsep}{os.environ['PATH']}")
        command = [
            "bash",
            "-c",
            'source "$1"; check_no_attached_images "$2"',
            "bash",
            str(self.script),
            str(self.image_root),
        ]
        return subprocess.run(command, env=environment, text=True, capture_output=True)

    def test_matching_attachment_is_reported_without_a_pipe(self):
        result = self.run_check(f"image-path : {self.image_root}\n")
        self.assertEqual(result.returncode, 1)

    def test_nonmatching_attachment_list_passes(self):
        result = self.run_check("image-path : /private/tmp/another-image.dmg\n")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_hdiutil_failure_is_propagated(self):
        result = self.run_check("", 77)
        self.assertEqual(result.returncode, 2)
        self.assertIn("could not inspect attached disk images", result.stderr)


class ProcessSubstitutionProducerTests(unittest.TestCase):
    def test_line_break_check_captures_find_status_before_reading_objects(self):
        script = (ROOT / "Scripts/check-line-breaks.sh").read_text()
        self.assertNotIn("< <(find", script)
        self.assertIn('find "$products/$module.build" -name \'*.o\' -type f -print0 > "$objects_file"', script)
        self.assertIn('failed to enumerate object files for $module', script)

    def test_line_break_check_propagates_find_failure_at_runtime(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "Scripts/line-breaks").mkdir(parents=True)
            (root / "Packages/MarkdownCore").mkdir(parents=True)
            shutil.copy(ROOT / "Scripts/check-line-breaks.sh", root / "Scripts/check-line-breaks.sh")
            (root / "Scripts/line-breaks/convert.swift").write_text("// fixture\n")
            fake_bin = root / "bin"
            fake_bin.mkdir()
            products = root / "products"
            products.mkdir()

            def fake_tool(name, body):
                tool = fake_bin / name
                tool.write_text("#!/bin/sh\n" + body)
                tool.chmod(0o755)

            fake_tool("swift", f"if [ \"$1\" = build ] && [ \"$4\" = --show-bin-path ]; then printf '%s\\n' {str(products)!r}; fi\n")
            fake_tool("swiftc", "exit 0\n")
            fake_tool("node", "exit 0\n")
            fake_tool("find", "echo should-not-be-consumed >&2\nexit 77\n")

            result = subprocess.run(
                [str(root / "Scripts/check-line-breaks.sh")],
                cwd=root,
                env={**os.environ, "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}"},
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn("failed to enumerate object files", result.stderr)


if __name__ == "__main__":
    unittest.main()
