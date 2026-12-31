"""Use both installed Release resources and the untouched renderer in an independent sandbox parent."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import struct
import subprocess
import tempfile
import time

SUPPORT = Path("docs/evidence/2026-12-15-pdf-export-input")
CHECK = runpy.run_path("docs/evidence/2026-12-20-export-render-and-typing/diagrams.py")


def digest(file):
    return sha256(file.read_bytes()).hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def stage(root, app):
    """Do not rewrite JS, inject telemetry or change the inherited child signature."""
    contents = root / "PDFProbeParent.app/Contents"
    host = contents / "MacOS/PDFProbeParent"
    host.parent.mkdir(parents=True)
    info = dict(CFBundleIdentifier="app.plainsong.editor.pdfprobeparent", CFBundleExecutable=host.name,
                CFBundleVersion="1", CFBundlePackageType="APPL", LSBackgroundOnly=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    renderer = app / "Contents/MacOS/PlainsongPDFRenderer"
    preview = app / "Contents/Resources/preview"
    shutil.copytree(preview, contents / "Resources/preview")
    child = host.with_name(renderer.name)
    shutil.copy2(renderer, child)
    subprocess.run(["xcrun", "swiftc", SUPPORT / "ProbeHost.swift", "-o", host], check=True)
    rights = root / "parent.plist"
    rights.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True, "com.apple.security.network.client": True}))
    subprocess.run(["codesign", "--sign", "-", "--entitlements", rights, contents.parent], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", contents.parent], check=True)
    require(digest(renderer) == digest(child), "Child changed")
    assets = {str(f.relative_to(preview)): digest(f) for f in preview.rglob("*") if f.is_file()}
    require(all(digest(contents / "Resources/preview" / file) == sha for file, sha in assets.items()), "Page changed")
    return host, dict(renderer=digest(child), preview=assets)


def capture(host, directory, count, product, theme):
    source = CHECK["source"](count)
    (directory / f"Mermaid-{count}.md").write_bytes(source)
    data = plistlib.dumps(dict(output=product, version=11, text=source.decode(), assets={}, fileKind="markdown",
                               theme=theme, lineBreaks="standard"), fmt=plistlib.FMT_BINARY)
    load = os.getloadavg()[0]
    before = time.monotonic()
    p = subprocess.run([host, "--container"], input=struct.pack(">Q", len(data)) + data, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, check=True, timeout=180)
    elapsed = time.monotonic() - before
    size, = struct.unpack(">Q", p.stdout[:8])
    message = plistlib.loads(p.stdout[8:8 + size])
    body = p.stdout[8 + size:]
    row = dict(sourceBytes=len(source), sourceSHA256=sha256(source).hexdigest(), diagrams=count, product=product,
               theme=theme, bytes=len(body), load=load, elapsedSeconds=round(elapsed, 3))
    if "ready" not in message:
        require(not body and message.get("renderFailed", {}).get("_0") == "timeout", "Unexpected refusal")
        return dict(row, outcome="timeout")
    reply = message["ready"]
    require(reply["version"] == 11 and reply["omissions"] == 0 and reply["bytes"] == len(body), "Wrong product")
    require(not reply["shrunkPages"], "Unexpected page shrink")
    path = directory / f"Mermaid-{count}.{product}"
    path.write_bytes(body)
    CHECK["check_" + product](path, count)
    timing = reply.get("timing")
    if timing:
        require(timing["version"] == 11, "Wrong timing revision")
        row["renderSeconds"] = round(timing["completedUptime"] - timing["sentUptime"], 6)
    return dict(row, outcome="ready", completedVersion=11, omissions=0, artifactSHA256=sha256(body).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("cases", nargs="+", help="COUNT:html|pdf:light|dark, one new helper for every case")
    args = parser.parse_args()
    args.output.mkdir(parents=True)
    with tempfile.TemporaryDirectory() as tmp:
        host, report = stage(Path(tmp), args.app)
        report["cases"] = args.cases
        report["runs"] = []
        for index, case in enumerate(args.cases, start=1):
            number, product, theme = case.split(":")
            folder = args.output / f"{index:02d}-{theme}"
            folder.mkdir()
            result = capture(host, folder, int(number), product, theme)
            print(index, case, result["outcome"], result["elapsedSeconds"], result["bytes"], flush=True)
            report["runs"].append(result)
            (args.output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
        require(all(row["outcome"] == "ready" for row in report["runs"]), "Unexpected timeouts")


if __name__ == "__main__":
    main()
