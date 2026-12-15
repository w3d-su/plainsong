import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import tempfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(binary):
    return hashlib.sha256(binary.read_bytes()).hexdigest()


def capture(host, container, document=None):
    request = dict(output="pdf", text=document or "# Release PDF\n\n測試 123\n", version=11, fileKind="markdown", theme="light",
                   lineBreaks="standard", assets={})
    data = plistlib.dumps(request, fmt=plistlib.FMT_BINARY)
    flags = ["--container"] if container else []
    if document:
        flags.append("--profile")
    result = subprocess.run([host, *flags], input=struct.pack(">Q", len(data)) + data, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, check=True, timeout=180)
    size = struct.unpack(">Q", result.stdout[:8])[0]
    message = plistlib.loads(result.stdout[8:8 + size])
    if not container and "renderFailed" in message:
        reason = message["renderFailed"]["_0"]
        require(reason.startswith("network-policy: "), reason)
        return dict(container=container, refusal=reason)
    receipt = message["ready"]
    length = len(document.encode()) if document else 0
    expected = {0: 0, 132076: 160, 1048962: 1274}[length]
    require(receipt["omissions"] == expected and receipt["timing"]["version"] == 11, "Wrong document")
    artifact = result.stdout[8 + size:]
    require(len(artifact) == receipt["bytes"] and artifact.startswith(b"%PDF-") and
            artifact.rstrip().endswith(b"%%EOF"), "Incomplete PDF")
    record = dict(container=container, bytes=len(artifact), version=receipt["timing"]["version"],
                  pdfSHA256=hashlib.sha256(artifact).hexdigest())
    if document:
        usage, = [line.split()[1:] for line in result.stderr.decode().splitlines() if line.startswith("PDF_USAGE ")]
        user, system, peak = map(float, usage)
        require(user > 0 and system > 0 and peak > 0, "Missing resource measurements")
        record.update(sourceBytes=length, omissions=expected, userMs=user, systemMs=system, maxRSSBytes=int(peak))
    return record


def check(app, folder, profile):
    source = app / "Contents/MacOS/PlainsongPDFRenderer"
    for binary in (app, source):
        subprocess.run(["codesign", "--verify", "--strict", binary], check=True)
    rights = plistlib.loads(subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", source]))
    require(rights == {"com.apple.security.app-sandbox": True, "com.apple.security.inherit": True},
            "Unexpected renderer entitlements")
    probe = folder / "PDFProbeParent.app"
    contents = probe / "Contents"
    executables = contents / "MacOS"
    executables.mkdir(parents=True)
    host = executables / "PDFProbeParent"
    child = executables / source.name
    shutil.copytree(app / "Contents/Resources/preview", contents / "Resources/preview")
    shutil.copy2(source, child)
    info = dict(CFBundleIdentifier="app.plainsong.editor.pdfprobeparent", CFBundleExecutable=host.name,
                CFBundleVersion="1", CFBundlePackageType="APPL", LSBackgroundOnly=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    entitlements = folder / "host.entitlements"
    entitlements.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True, "com.apple.security.network.client": True}))
    subprocess.run(["xcrun", "swiftc", Path(__file__).with_name("ProbeHost.swift"), "-o", host], check=True)
    subprocess.run(["codesign", "--sign", "-", "--entitlements", entitlements, probe], check=True)
    subprocess.run(["codesign", "--verify", "--strict", "--deep", probe], check=True)
    require(digest(child) == digest(source), "Renderer changed during staging")
    if profile:
        fixture = Path(__file__).resolve().parents[3] / "Fixtures/large-1mb.md"
        require(digest(fixture) == "d174f48ea6175db568abe44e5b71e82ee92f1cf9c0ed081d8f8308cc1961d247", "Changed fixture")
        full = fixture.read_bytes().decode()
        short = full[:full.index("## Section 00161")]
        series = [capture(host, True, document) for document in (short, full, full, short)]
    else:
        series = [capture(host, container) for container in (False, True, True, False)]
    return dict(sha256=digest(source), executableBytes=source.stat().st_size, entitlements=rights, runs=series)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("--profile", action="store_true")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        print(json.dumps(check(options.app.resolve(), Path(temp), options.profile), indent=2))
