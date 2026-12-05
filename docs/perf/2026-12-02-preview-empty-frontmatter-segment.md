# Editing Markdown after a frontmatter-only segment

The 1 MiB fixture had a 17,000-character scalar added inside its opening YAML block. This makes the first segment emit zero DOM nodes. On `80ed3ebc`, editing prose halfway through the file rebuilt the full preview DOM input. The updated renderer records zero as a known node count. It reuses unchanged nodes at their existing source lines or shifts a retained suffix when all its nodes moved by the same number of lines.

## WKWebView measurements

Measured December 2, 2026 on the same arm64 Mac running macOS build `26A428` and Xcode 27.0 `27A5194q`. Each sample measures a render request through the matching `renderComplete` bridge message. The editor's typing debounce and physical display latency are outside this interval.

| Edit halfway through the document | Before, ms | After, ms | Median before → after, ms |
| --- | --- | --- | --- |
| Change one word | 151.04, 137.26, 138.52, 164.47, 138.72, 190.93 | 14.75, 12.98, 14.54, 13.02, 13.90, 14.19 | 144.88 → 14.05 |
| Insert a paragraph | 267.64, 291.35, 290.33, 281.85, 297.76, 308.01 | 29.53, 29.17, 29.01, 31.46, 27.09, 30.57 | 290.84 → 29.35 |

## Reproduction

Build the baseline and updated bundles separately. Their SHA-256 digests were `80535b41c6f1e8a83b7b4140f31e4530a2f65f4b32fe9220fa037753803625f1` and `f7cef5cf8aae47377068724b612ef88dc17e1bcaad3e221abd4cd2829c423407`. From the updated checkout, prepare the fixtures in a temporary directory.

```sh
probe_dir=$(mktemp -d)
python3 - "$probe_dir" <<'PY'
from pathlib import Path
import sys

target = Path(sys.argv[1]) / "Fixtures"
target.mkdir()
for name in ("meeting-notes.md", "perf-100kb.md", "large-1mb.md"):
    data = (Path("Fixtures") / name).read_bytes()
    (target / name).write_bytes(data.replace(b"---\n", b"---\nprobe: " + b"a" * 17000 + b"\n", 1))
PY
swiftc Scripts/measure-split-preview.swift -o "$probe_dir/probe"
cd "$probe_dir"
```

Run `./probe /absolute/path/to/App/Resources/preview/index.html` four times in baseline, updated, updated, baseline order. The `large-1mb.md` rows above use the fixture with SHA-256 `b0f52f16f87c8668bd4e8b3bac7a4159a7c3cc9da729f044b10202810dd863c2`. Each process primes a fresh WebView and warms it with one edit before taking three samples per edit type.

The `segmented-preview.test.ts` bridge tests also edit the invisible prefix itself, check that it triggers zero HTML parses, and click a retained checkbox to verify its source line. A separate case changes two invisible segments by different line counts and compares the resulting DOM with a fresh whole-document render.
