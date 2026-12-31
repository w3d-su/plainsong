"""Direct behavior tests for the whitespace diff contract."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "Scripts/check-diff-whitespace.py"


class DiffCheckTests(unittest.TestCase):
    def make_repository(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / "Scripts").mkdir()
        (root / "Scripts/check-diff-whitespace.py").write_bytes(SCRIPT.read_bytes())
        self.run_git(root, "init", "-q")
        self.run_git(root, "config", "user.name", "Fixture")
        self.run_git(root, "config", "user.email", "fixture@example.invalid")
        (root / "tracked.txt").write_text("clean\n")
        self.run_git(root, "add", ".")
        self.run_git(root, "commit", "-qm", "base")
        return root

    def run_git(self, root, *arguments):
        return subprocess.run(["git", *arguments], cwd=root, check=True, capture_output=True, text=True)

    def run_check(self, root, base="HEAD"):
        return subprocess.run(
            [sys.executable, str(root / "Scripts/check-diff-whitespace.py")],
            cwd=root,
            env={**os.environ, "DIFF_BASE": base},
            capture_output=True,
            text=True,
        )

    def test_rejects_trailing_whitespace_in_each_nonignored_git_state(self):
        for state in ("unstaged", "staged", "untracked"):
            with self.subTest(state=state):
                root = self.make_repository()
                if state == "untracked":
                    (root / "new.txt").write_text("bad  \n")
                else:
                    (root / "tracked.txt").write_text("bad  \n")
                    if state == "staged":
                        self.run_git(root, "add", "tracked.txt")
                result = self.run_check(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("trailing whitespace", result.stdout)

    def test_excludes_preview_bundle_in_tracked_unstaged_and_staged_states(self):
        root = self.make_repository()
        bundle = root / "App/Resources/preview/bundle.js"
        bundle.parent.mkdir(parents=True)
        bundle.write_text("const template = `literal\t\n`;\n")
        self.run_git(root, "add", str(bundle.relative_to(root)))
        self.run_git(root, "commit", "-qm", "bundle")

        bundle.write_text("const template = `changed\t\n`;\n")
        self.assertEqual(self.run_check(root).returncode, 0)
        self.run_git(root, "add", str(bundle.relative_to(root)))
        self.assertEqual(self.run_check(root).returncode, 0)

    def test_excludes_an_untracked_preview_bundle(self):
        root = self.make_repository()
        bundle = root / "App/Resources/preview/bundle.js"
        bundle.parent.mkdir(parents=True)
        bundle.write_text("const template = `literal\t\n`;\n")
        result = self.run_check(root)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
