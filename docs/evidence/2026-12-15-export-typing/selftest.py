import contextlib
import gzip
import io
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

import analyze
from inputs import EDITOR, EXPORT, FIXTURE_SHA, FOUR, PAIR, PINS, PROBES, git, sha
import replay


def archive_rows(revision, file):
    data = git("show", f"{revision}:docs/evidence/{file}")
    return [line.split() for line in gzip.decompress(data).decode().splitlines()]


def sample(index, arm, paced, scheduled):
    rows = [f"host /example/{arm}/{analyze.HOST}", "run Release 8.5"]
    rows.extend("paced " + " ".join(row[3:]) for row in paced if row[0] == str(index) and row[3] == "return")
    original = [row[2:] for row in scheduled if row[0] == str(index)]
    rows.append(" ".join(original[0]))
    for product in ("idle", "pdf", "html"):
        if product != "idle":
            rows.append(next(" ".join(row) for row in original if row[:2] == ["source", product]))
        keys = [row for row in original if row[:2] == ["key", product]]
        previous = 0
        for _, _, position, delay, handler, handler_cpu, update, display, cpu in keys:
            deadline = 40 + 80 * int(position)
            start = deadline + float(delay)
            end = start + float(display)
            rows.append(f"key {product} {position} {deadline} {previous} {start} {handler} "
                        f"{handler_cpu} {update} {end} {cpu}")
            previous = end
        rows.append(f"end {product} {len(keys)}")
        if product == "idle":
            continue
        for label in (product + "-keys", product):
            export = next(row for row in original if row[:2] == ["export", label])
            slices = [" ".join(row) for row in original if row[:2] == ["slice", label]]
            rows.append(" ".join(export) + f" 1.0 {len(slices)}")
            rows.extend(slices)
    return rows + ["complete"]


class ReplayChecks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        paced = archive_rows(EDITOR, "2026-12-14-editor-ablation/pair.tsv.gz")
        original = archive_rows(EXPORT, "2026-12-15-export-input/quiet-samples.txt.gz")
        cls.samples = [sample(index, arm, paced, original) for index, arm in enumerate(PAIR, 1)]

    def read(self, arms, samples):
        matrix = "pair" if len(arms) == 8 else "four"
        lines = [f"G1 {matrix} short"]
        for index, (arm, records) in enumerate(zip(arms, samples), 1):
            lines.extend(f"{index} {arm} {row}" for row in records)
        with tempfile.TemporaryDirectory() as folder:
            archive = Path(folder) / "input.gz"
            archive.write_bytes(gzip.compress(("\n".join(lines) + "\n").encode()))
            return analyze.read(archive)

    def test_busy_admission(self):
        lease = object()
        exclusive = replay.fcntl.LOCK_EX
        attempt = exclusive | replay.fcntl.LOCK_NB
        with mock.patch.object(replay.fcntl, "flock", side_effect=[BlockingIOError(), None]) as lock:
            with contextlib.redirect_stdout(io.StringIO()):
                replay.acquire(lease, no_wait=False)
            self.assertEqual(lock.call_args_list, [mock.call(lease, attempt), mock.call(lease, exclusive)])
        with mock.patch.object(replay.fcntl, "flock", side_effect=BlockingIOError()) as lock:
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as stopped:
                replay.acquire(lease, no_wait=True)
            self.assertEqual(stopped.exception.code, 75)
            lock.assert_called_once_with(lease, attempt)

    def test_archive_arithmetic(self):
        launches = self.read(PAIR, self.samples)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            analyze.report(launches)
        results = [line.split("\t") for line in output.getvalue().splitlines()]
        for arm, label, action, count, p95, misses in (
            ("main", "pdf", "both", 60, 13.972, 1),
            ("combined", "pdf", "both", 58, 7.412, 0),
            ("main", "html", "both", 96, 51.443, 10),
            ("combined", "html", "both", 92, 15.078, 4),
            ("combined", "pdf", "backspace", 28, 7.236, 0),
        ):
            row = next(row for row in results if row[:4] == [arm, label, "all", action])
            self.assertEqual((int(row[4]), float(row[-3]), int(row[-1])), (count, p95, misses))
        paced = next(row for row in results if row[:4] == ["combined", "paced", "all", "backspace"])
        self.assertEqual((paced[4], paced[13]), ("48", "2"))
        self.assertEqual([int(row[4]) for row in results if row[:4] == ["3", "combined", "paced", "backspace"]],
                         [17, 19])

    def test_four_and_full(self):
        samples = [[row.replace("/main/", f"/{arm}/") for row in self.samples[0]] for arm in FOUR]
        self.assertEqual(len(self.read(FOUR, samples)), 16)
        full = [row.replace("source pdf 132076", "source pdf 1048962").replace(" 160 847850 ", " 1274 847850 ")
                for row in self.samples[0]]
        analyze.parse(full, "main", True)
        with self.assertRaises(ValueError):
            analyze.parse(full, "main", False)

    def test_finish_boundary_and_backlog(self):
        rows = self.samples[0].copy()
        index = next(index for index, row in enumerate(rows) if row.startswith("key pdf 15 "))
        rows[index] = "key pdf 15 1240 1250 1260 1 1 5 1270 5"
        following = rows[index + 1].split()
        following[4] = "1270"
        rows[index + 1] = " ".join(following)
        export = next(index for index, row in enumerate(rows) if row.startswith("export pdf-keys "))
        for finish, active in ((1240, False), (1241, True)):
            fields = rows[export].split()
            fields[6] = str(finish)
            rows[export] = " ".join(fields)
            _, _, keys, _ = analyze.parse(rows, "main", False)
            key = next(key for key in keys if key["label"] == "pdf" and key["index"] == 15)
            self.assertEqual((key["active"], key["backlog"], key["wait"], key["total"]), (active, 10, 20, 30))

    def test_missing_or_invalid_evidence(self):
        for prefix in ("paced return delete 3 ", "source pdf", "key pdf 17 ", "end html",
                       "slice pdf-keys", "export html ", "complete"):
            rows = self.samples[0].copy()
            del rows[next(index for index, row in enumerate(rows) if row.startswith(prefix))]
            with self.subTest(prefix=prefix), self.assertRaises(ValueError):
                analyze.parse(rows, "main", False)
        for old, new in (("run Release", "run Debug"), ("source pdf", "source html"),
                         ("key pdf 0 40 ", "key pdf 0 nan "), ("key idle 1 ", "key idle 0 "),
                         (" 160 847850 ", " 0 847850 "), ("end pdf 32", "end pdf 30")):
            with self.subTest(old=old), self.assertRaises(ValueError):
                analyze.parse([row.replace(old, new) for row in self.samples[0]], "main", False)
        with self.assertRaises(ValueError):
            self.read(PAIR, self.samples[:-1])
        with self.assertRaises(ValueError):
            self.read(PAIR, self.samples[::-1])

    def test_receipts(self):
        replay.verify_build("** TEST BUILD SUCCEEDED **\nSwiftCompile normal arm64 Probe.swift\n"
                            "-module-name PerformanceTests -O ", {"PerformanceTests/Probe.swift"})
        with self.assertRaises(ValueError):
            replay.verify_build("** TEST BUILD SUCCEEDED **", {"PerformanceTests/Probe.swift"})
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "test.log"
            host = Path(folder).resolve() / "main" / analyze.HOST
            case = f"Test Case '-[PerformanceTests.AppBackedEditorPerformanceTests {analyze.METHOD}]'"
            text = (f"{case} started.\ninterop: EXPORT_INPUT host {host} END_SAMPLE\n"
                    "REVIEW384 return insert 2 END_SAMPLEssertions.webkit\n"
                    f"{case} passed (1 second).\nExecuted 1 test, with 0 failures\n** TEST EXECUTE SUCCEEDED **")
            log.write_text(text)
            self.assertEqual(analyze.extract(log, host), [f"host {host}", "paced return insert 2"])
            alias = Path(folder) / "alias"
            alias.symlink_to(Path(folder).resolve(), target_is_directory=True)
            aliased_host = alias / "main" / analyze.HOST
            log.write_text(text.replace(str(host), str(aliased_host)))
            self.assertEqual(analyze.extract(log, host)[0], f"host {aliased_host}")
            with self.assertRaises(ValueError):
                analyze.extract(log, Path(folder) / "editor" / analyze.HOST)
            with self.assertRaises(ValueError):
                analyze.extract(log, host.parent)
            for damaged in ["2", "2 END_SAMPLE EXPORT_INPUT complete END_SAMPLE"]:
                log.write_text(text.replace("2 END_SAMPLE", damaged))
                with self.assertRaises(ValueError):
                    analyze.extract(log, host)
            log.write_text(text.replace("passed", "skipped"))
            with self.assertRaises(ValueError):
                analyze.extract(log, host)

    def test_simulated_launches_and_reconstruction(self):
        def fake_launch(command, cwd, log, timeout, environment):
            self.assertIn("test-without-building", command)
            self.assertIn("-only-testing:PerformanceTests/" + analyze.CASE, command)
            self.assertEqual(environment["TEST_RUNNER_PLAINSONG_EXPORT_INPUT"], "1")
            self.assertEqual(environment["TEST_RUNNER_PLAINSONG_FULL_PDF"], "0")
            number = int(log.name.split("-")[1])
            case = f"Test Case '-[PerformanceTests.AppBackedEditorPerformanceTests {analyze.METHOD}]'"
            lines = [case + " started."]
            for row in self.samples[number - 1]:
                record = row.replace("/example/", str(cwd.parent) + "/")
                lines.append(record.replace("paced ", "REVIEW384 ") if record.startswith("paced ")
                             else "EXPORT_INPUT " + record)
            lines[1:] = [item + " END_SAMPLE" for item in lines[1:]]
            lines.extend([case + " passed (1 second).", "Executed 1 test, with 0 failures", "** TEST EXECUTE SUCCEEDED **"])
            log.write_text("\n".join(lines))

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory).resolve()
            work = output / "build"
            manifest = dict(order=PAIR, products={}, launches=[], tests=PROBES,
                            pins=PINS, fixture=FIXTURE_SHA, fullPDF=False)
            for arm in set(PAIR):
                folder = work / arm
                spec = "mock.xctestrun"
                for path in (folder / replay.APP_BINARY, folder / replay.TEST_BINARY, folder / spec):
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(arm.encode())
                digest = sha(arm.encode())
                manifest["products"][arm] = dict(spec=spec, spec_sha=digest, app=digest, test=digest)
            options = SimpleNamespace(full_pdf=False, max_load=None)
            with mock.patch.object(replay, "run", fake_launch), mock.patch.object(replay, "admit", return_value=8.5):
                with contextlib.redirect_stdout(io.StringIO()):
                    replay.measure(work, output, manifest, options)
            summary = io.StringIO()
            with contextlib.redirect_stdout(summary):
                analyze.report(analyze.read(output))
            self.assertEqual(summary.getvalue(), (output / "summary.tsv").read_text())
            (output / manifest["launches"][0]["log"]).write_text("truncated")
            with self.assertRaisesRegex(ValueError, "Changed log"):
                analyze.read(output)


if __name__ == "__main__":
    unittest.main(verbosity=2)
