from pathlib import Path
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "context-eval"))
from evidence import bundle, trial_files
from grade import benchmark, check_blind, probe
from trial import write_json


REPORT = Path(__file__).resolve().parents[3] / "docs/evaluations/agent-context"


class ContextEvaluationTests(unittest.TestCase):
    @unittest.skipUnless((REPORT / "replay-inputs.gitpack").exists(),
                         "the evaluation archives are not in the tree; docs/evaluations/agent-context/README.md "
                         "says how to restore them")
    def test_deployment_replays_from_files_without_git_history(self):
        root = Path(__file__).resolve().parents[3]
        with tempfile.TemporaryDirectory() as temporary:
            snapshot = Path(temporary)
            scripts = snapshot / "Scripts/context-eval"
            shutil.copytree(root / "Scripts/context-eval", scripts, ignore=shutil.ignore_patterns("__pycache__"))
            report = Path("docs/evaluations/agent-context")
            (snapshot / report).mkdir(parents=True)
            for name in ["registration.json", "release-registration.json", "focused-registration.json",
                         "focused-receipt-hashes.json", "focused-replicates.tar.gz", "focused-scorecard.json",
                         "replay-inputs.gitpack"]:
                shutil.copyfile(root / report / name, snapshot / report / name)
            result = subprocess.run([sys.executable, "-B", scripts / "replay_archive.py", "focused"],
                                    cwd=snapshot, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("3 archived runs", result.stdout)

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

    def test_first_worker_without_a_submission_still_publishes_evidence(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            baseline = folder / "baseline"
            (baseline / "build-input").mkdir(parents=True)
            (baseline / "build-input/main.swift").write_text("reference driver")
            (baseline / "probe").touch()
            (folder / "registration.json").touch()
            write_json(folder / "allocation.json", [{"id": "first"}])
            worker = folder / "first"
            worker.mkdir()
            for name in ["wire", "audit", "probes", "packet", "judge"]:
                write_json(worker / f"{name}.json", None)
            write_json(worker / "worker.json", {"submitted": False, "turns": 8})
            archive = folder / "evidence.tar.gz"
            bundle(archive, trial_files(folder))
            with tarfile.open(archive) as packed:
                self.assertEqual(packed.extractfile("driver-as-tested.swift").read(), b"reference driver")
                self.assertNotIn("first/probe", packed.getnames())
            original = archive.read_bytes()
            (worker / "judge.json").unlink()
            with self.assertRaises(FileNotFoundError):
                bundle(archive, trial_files(folder))
            self.assertEqual(archive.read_bytes(), original)

    def test_failed_candidate_timings_leave_performance_points_at_zero(self):
        reference, candidate = Path("reference"), Path("candidate")
        for bad in (subprocess.TimeoutExpired("probe", 45), subprocess.CalledProcessError(1, "probe"),
                    ValueError("invalid duration"), (20, 999)):
            with self.subTest(bad=bad), patch("grade.duration", side_effect=[(40, 42), bad]):
                pairs, ratio, reason = benchmark(reference, candidate)
                self.assertEqual((pairs, ratio), ([], 0))
                self.assertIn("candidate", reason)
        with patch("grade.duration", side_effect=lambda path: (40 if path == reference else 20, 42)):
            pairs, ratio, failure = benchmark(reference, candidate)
            self.assertEqual((len(pairs), ratio, failure), (7, 2, None))

    def test_baseline_failure_remains_an_infrastructure_error(self):
        with patch("grade.duration", side_effect=ValueError("invalid duration")):
            with self.assertRaisesRegex(RuntimeError, "baseline"):
                benchmark(Path("reference"), Path("candidate"))
