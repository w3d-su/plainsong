from pathlib import Path
import os
import sys
import tempfile
import unittest


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "context-eval"))
from evidence import bundle
from grade import check_blind, probe
from trial import write_json


class ContextEvaluationTests(unittest.TestCase):
    def test_non_submission_scores_zero_without_building(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            write_json(folder / "worker.json", {"submitted": False, "turns": 8})
            result = probe(folder, None)
            self.assertEqual(sum(result["checks"]), 0)
            self.assertIsNone(result["packet"])

    def test_reject_judge_packet_leaks(self):
        for clue in ("agent.md §12", "AGENTS.md", "§ 17", "condition A", "arm C", "codex/feature", "8e1" * 14):
            with self.subTest(clue=clue), self.assertRaises(ValueError):
                check_blind({"diff": "+" + clue}, ["8e1" * 14])
        check_blind({"diff": "+return encoded"}, ["opaque-run-id"])

    def test_archive_bytes_ignore_input_order_paths_and_time(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            source = folder / "source"
            source.write_text("recorded bytes")
            files = {"z/probe": source, "a/log": source}
            bundle(folder / "one", files)
            os.utime(source, (1000000, 1000000))
            bundle(folder / "two", dict(reversed(list(files.items()))))
            self.assertEqual((folder / "one").read_bytes(), (folder / "two").read_bytes())
