import re
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[3]
MARKDOWN_FILES = (
    ROOT / "docs/ios/evidence/pr221-followup-20261026/historical-m0/results.md",
    ROOT / "docs/ios/evidence/pr221-race-fixes-20261026/historical-m0/results.md",
)


class IOSDocumentLinkTests(unittest.TestCase):
    def test_selected_ios_evidence_links_resolve(self):
        for markdown in MARKDOWN_FILES:
            text = markdown.read_text()
            for target in re.findall(r"\[[^]]+\]\(([^)]+)\)", text):
                with self.subTest(markdown=markdown.relative_to(ROOT), target=target):
                    if target.startswith(("http://", "https://", "mailto:", "#")):
                        continue
                    relative = target.split("#", 1)[0]
                    self.assertTrue(relative)
                    self.assertTrue((markdown.parent / relative).is_file())


if __name__ == "__main__":
    unittest.main()
