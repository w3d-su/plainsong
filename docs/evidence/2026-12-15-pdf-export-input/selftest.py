import contextlib
import gzip
import io
import itertools
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import compare


class AnalysisTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.directory.cleanup)
        root = Path(cls.directory.name)
        cls.inputs, cls.replay = compare.load_harness(root)
        cls.original = root / "original.gz"
        cls.original.write_bytes(compare.git("show", f"{compare.G}:{compare.HARNESS}/samples.txt.gz"))
        cls.control = root / "control.gz"
        rows = gzip.decompress(cls.original.read_bytes()).decode().splitlines()[1:]
        groups = itertools.groupby((row.split(" ", 2) for row in rows), key=lambda row: row[:2])
        controls = {"main": [], "pdf": []}
        for (_, arm), group in groups:
            if arm in ("main", "combined"):
                name = "main" if arm == "main" else "pdf"
                controls[name].append([row[2].replace("/combined/", "/pdf/") for row in group])
        cls.records = ["PDF1 short"]
        for index, arm in enumerate(compare.ORDER, 1):
            cls.records.extend(f"{index} {arm} {row}" for row in controls[arm].pop(0))

    def summarize(self, rows):
        self.control.write_bytes(gzip.compress(("\n".join(rows) + "\n").encode()))
        with contextlib.redirect_stdout(io.StringIO()) as output:
            compare.summarize(self.control, self.replay)
        return output.getvalue()

    def test_optional_integration_records_both_revisions_and_the_resulting_tree(self):
        base = compare.BASE
        self.assertEqual(compare.revisions(base, None, self.inputs), dict(main=base, pdf=base))
        integrated = compare.revisions(base, base, self.inputs)
        tree = compare.git("rev-parse", base + "^{tree}").decode().strip()
        self.assertEqual(integrated, dict(main=base, pdf=base, reviewBase=base, integratedTree=tree))
        with self.assertRaisesRegex(ValueError, "Different review base"):
            compare.revisions(base, self.inputs.MAIN, self.inputs)

    def test_only_the_separate_e9_files_can_differ_from_the_pinned_inputs(self):
        base = compare.BASE
        self.assertTrue(compare.E9_ONLY.isdisjoint(self.inputs.PROBES))
        changed = sorted(compare.E9_ONLY)
        with patch.object(compare, "git", side_effect=[base.encode(), base.encode(), "\n".join(changed).encode()]):
            self.assertEqual(compare.revisions(base, None, self.inputs), dict(main=base, pdf=base))
        for path in [*self.inputs.PROBES, self.inputs.FIXTURE, "Package.resolved", "PerformanceTests/Other.swift"]:
            files = "\n".join(changed + [path]).encode()
            with self.subTest(path=path), patch.object(compare, "git", side_effect=[base.encode(), base.encode(), files]):
                with self.assertRaisesRegex(ValueError, "Inputs changed"):
                    compare.revisions(base, None, self.inputs)

    def test_matched_samples_exclude_startup_and_the_longer_arms_tail(self):
        self.summarize(self.records)
        launches = compare.read_launches(self.control, self.replay)
        with contextlib.redirect_stdout(io.StringIO()) as output:
            compare.matched(self.control, self.replay)
        rows = [line.split("\t") for line in output.getvalue().splitlines()[1:]]
        for product in ("pdf", "html"):
            expected = []
            for first, second in zip(launches[::2], launches[1::2]):
                sizes = [sum(k["label"] == product and k["active"] for k in arm[1][2]) for arm in (first, second)]
                expected.append(min(sizes) - 2)
            for arm in ("main", "pdf"):
                self.assertEqual([int(row[3]) for row in rows if row[0] == product and row[2] == arm],
                                 expected + [sum(expected)])

    def test_original_g_report(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.replay.analyze.report(self.replay.analyze.read(self.original))
        self.assertEqual(output.getvalue().encode(), compare.git("show", f"{compare.G}:{compare.HARNESS}/summary.tsv"))

    def test_solo_export_below_trace_threshold(self):
        for product in ("pdf", "html"):
            rows = [row.rsplit(" ", 1)[0] + " 0" if row.startswith(f"2 pdf export {product} ") else row
                    for row in self.records if not row.startswith(f"2 pdf slice {product} ")]
            result = self.summarize(rows)
            self.assertTrue(any(row.startswith("2\tpdf\t") and row.split("\t")[4] == product
                                and row.endswith("\t-\t-") for row in result.splitlines()))

    def test_missing_input_or_receipt(self):
        self.summarize(self.records)
        for prefix in ["2 pdf key pdf 0 ", "3 pdf export pdf-keys ", "4 main complete", "7 main host "]:
            with self.subTest(prefix=prefix):
                rows = [row for row in self.records if not row.startswith(prefix)]
                self.assertEqual(len(rows), len(self.records) - 1)
                with self.assertRaises(ValueError):
                    self.summarize(rows)


if __name__ == "__main__":
    unittest.main()
