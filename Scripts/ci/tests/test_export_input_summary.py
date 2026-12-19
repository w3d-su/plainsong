import contextlib
import gzip
import io
from pathlib import Path
import runpy
import unittest


EVIDENCE = Path(__file__).resolve().parents[3] / "docs/evidence/2026-12-15-export-input"
summarize = runpy.run_path(str(EVIDENCE / "summarize.py"))["summarize"]


class ExportInputSummaryTests(unittest.TestCase):
    def setUp(self):
        with gzip.open(EVIDENCE / "samples.txt.gz", "rt") as archive:
            self.rows = archive.readlines()

    def test_deadlines_account_for_all_pdf_events_before_and_after_dispatch(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            summarize(self.rows, complete=True)
        phases = ("beforeInspection", "awaitingDispatch", "rendering", "afterRender", "finishing")
        totals = {}
        for line in output.getvalue().splitlines():
            fields = line.split()
            if fields[:2] == ["after", "pdf"] and fields[2] in (*phases, "both"):
                totals[fields[2]] = int(fields[3]), int(fields[-1])
        self.assertEqual(totals["beforeInspection"], (4, 3))
        self.assertEqual(totals["awaitingDispatch"], (12, 4))
        counts = [totals.get(name, (0, 0)) for name in phases]
        self.assertEqual(sum(events for events, _ in counts), totals["both"][0])
        self.assertEqual(sum(misses for _, misses in counts), totals["both"][1])

    def test_mixed_or_missing_product_order_is_rejected(self):
        first, second = [index for index, row in enumerate(self.rows) if " source " in row][:2]
        self.rows[first], self.rows[second] = self.rows[second], self.rows[first]
        with self.assertRaisesRegex(ValueError, "same order"):
            summarize(self.rows, complete=True)
        del self.rows[second]
        with self.assertRaisesRegex(ValueError, "same order"):
            summarize(self.rows, complete=True)

    def test_replay_archives_keep_product_order_and_pdf_deadlines(self):
        for name, order, expected in (
            ("quiet-samples.txt.gz", "html pdf", (58, 0)),
            ("pdf-first-samples.txt.gz", "pdf html", (70, 3)),
        ):
            with self.subTest(name=name), gzip.open(EVIDENCE / name, "rt") as archive:
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    summarize(archive, complete=True)
                lines = output.getvalue().splitlines()
                self.assertIn(f"Export order {order}", lines)
                row, = (line.split() for line in lines if line.startswith("after pdf both "))
                self.assertEqual((int(row[3]), int(row[-1])), expected)

    def test_pdf_first_replay_warms_each_product_before_measuring_it(self):
        path = EVIDENCE.parent / "2026-12-16-export-input/pdf-first-samples.txt.gz"
        with gzip.open(path, "rt") as archive:
            rows = archive.readlines()
        with contextlib.redirect_stdout(io.StringIO()) as output:
            summarize(rows, complete=True)
        self.assertIn("Export order pdf html", output.getvalue().splitlines())
        windows = {}
        for row in rows:
            launch, arm, kind, label, *_ = row.split()
            if kind == "export":
                windows.setdefault((launch, arm), []).append(label)
        self.assertEqual(len(windows), 8)
        for launch, labels in windows.items():
            with self.subTest(launch=launch):
                self.assertEqual(labels, ["pdf-cold", "pdf", "pdf-keys", "html-cold", "html", "html-keys"])
