from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


CLASSIFIER = Path(__file__).resolve().parents[1] / "docs-only.py"


class DocsOnlyTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name)
        self.git("init", "-q")
        self.git("config", "user.name", "CI fixture")
        self.git("config", "user.email", "ci@example.test")
        self.git("commit", "--allow-empty", "-qm", "base")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, text=True).strip()

    def commit_file(self, path):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text("fixture")
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture")

    def classify(self, base="HEAD^"):
        result = subprocess.run([sys.executable, CLASSIFIER, base, "HEAD"], cwd=self.repo,
                                capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def test_document_pushes_skip_the_suite(self):
        self.commit_file("docs/guides/local\nsetup.md")
        self.commit_file("CHANGELOG.md")
        self.commit_file("docs/getting-started.txt")
        self.assertEqual(self.classify("HEAD~3"), "true")

    def test_mixed_push_checks_earlier_commits_and_both_ends_of_moves(self):
        self.commit_file("App/source.swift")
        self.commit_file("docs/guide.md")
        self.assertEqual(self.classify("HEAD~2"), "false")
        self.git("mv", "App/source.swift", "docs/source.md")
        self.git("commit", "-qm", "move")
        self.assertEqual(self.classify(), "false")

    def test_evidence_and_build_inputs_run_the_suite(self):
        for path in ("docs/perf-log.md", "docs/evidence/receipt.md", "docs/evaluations/agent-context/README.md",
                     "docs/ios/evidence/result.md", "docs/third-party/Sparkle-2.10.0-LICENSE.txt", "agent.md",
                     "LICENSE", "LICENSE.md"):
            with self.subTest(path=path):
                self.commit_file(path)
                self.assertEqual(self.classify(), "false")

    def test_unknown_or_empty_diff_runs_the_suite(self):
        self.assertEqual(self.classify("0" * 40), "false")
        self.assertEqual(self.classify("HEAD"), "false")
