from pathlib import Path
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts/context-eval"))
from grade import build, duration
from probe_sandbox import compile_probe, run_probe
from trial import TARGET


@unittest.skipUnless(sys.platform == "darwin", "native encoder grading runs on macOS")
class NativeProbeTests(unittest.TestCase):
    def test_reference_probe_and_timing_run_inside_sandbox(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            binary = folder / "probe"
            self.assertTrue(build(folder, ROOT, binary, (ROOT / TARGET).read_bytes()),
                            (folder / "compiler.log").read_text())
            self.assertEqual(run_probe(binary, timeout=30).split(), [b"1"] * 5)
            self.assertGreater(duration(binary)[0], 0)

    def test_run_cannot_read_or_change_sibling_receipt(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            receipt = folder / "receipt"
            receipt.write_text("original")
            staging = folder / "input"
            staging.mkdir()
            for name in ("WorkspacePathByteKey.swift", "WorkspaceDisplayNodeID.swift"):
                (staging / name).touch()
            (staging / "main.swift").write_text("""
import Foundation
let url = URL(fileURLWithPath: CommandLine.arguments[1])
print((try? Data(contentsOf: url)) == nil)
print((try? Data().write(to: url)) == nil)
print(ProcessInfo.processInfo.environment["HOME"] == nil)
""")
            binary = folder / "probe"
            result = compile_probe(staging, binary)
            self.assertEqual(result.returncode, 0, result.stderr.decode())
            self.assertEqual(run_probe(binary, str(receipt), timeout=10).split(), [b"true"] * 3)
            self.assertEqual(receipt.read_text(), "original")
