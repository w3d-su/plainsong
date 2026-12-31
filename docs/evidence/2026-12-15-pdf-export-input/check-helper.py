import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import select
import shutil
import socketserver
import struct
import subprocess
import tempfile
import threading
import time


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(binary):
    return hashlib.sha256(binary.read_bytes()).hexdigest()


def capture(host, container, document=None, output="pdf", delayed=False, version=11, expected_failure=None):
    request = dict(output=output, text=document or "# Release PDF\n\n測試 123\n", version=version, fileKind="markdown", theme="light",
                   lineBreaks="standard", assets={})
    data = plistlib.dumps(request, fmt=plistlib.FMT_BINARY)
    flags = ["--container"] if container else []
    if document:
        flags.append("--profile")
    started = time.monotonic()
    result = subprocess.run([host, *flags], input=struct.pack(">Q", len(data)) + data, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, check=True, timeout=180)
    elapsed = time.monotonic() - started
    size = struct.unpack(">Q", result.stdout[:8])[0]
    message = plistlib.loads(result.stdout[8:8 + size])
    if expected_failure:
        require(message.get("renderFailed", {}).get("_0") == expected_failure, f"Unexpected reply {message}")
        require(len(result.stdout) == 8 + size, "A refused render returned artifact bytes")
        if expected_failure == "timeout":
            require(elapsed >= 15, "The export deadline fired early")
        return dict(output=output, requestedVersion=version, refusal=expected_failure, bytes=0,
                    elapsedSeconds=round(elapsed, 3))
    if not container and "renderFailed" in message:
        reason = message["renderFailed"]["_0"]
        require(reason.startswith("network-policy: "), reason)
        return dict(container=container, refusal=reason)
    require("ready" in message, f"Renderer refused {len(request['text'].encode())} bytes: {message}")
    receipt = message["ready"]
    length = len(document.encode()) if document else 0
    expected = {0: 0, 132076: 160, 1048962: 1274}[length]
    require(receipt["omissions"] == expected and receipt["version"] == version, "Wrong document")
    artifact = result.stdout[8 + size:]
    require(len(artifact) == receipt["bytes"], "Invalid payload length")
    if output == "html":
        require(artifact.startswith(b"<!DOCTYPE html>\n") and artifact.endswith(b"</html>\n")
                and "測試 123" in artifact.decode(), "Incomplete HTML")
    else:
        require(artifact.startswith(b"%PDF-") and artifact.rstrip().endswith(b"%%EOF"), "Incomplete PDF")
    record = dict(container=container, bytes=len(artifact), version=receipt["version"])
    if delayed:
        require(elapsed >= 2.5 and receipt.get("timing") is None, "The dispatch watchdog did not release the render")
        record.update(elapsedSeconds=round(elapsed, 3), timing=None)
    record[output + "SHA256"] = hashlib.sha256(artifact).hexdigest()
    if document:
        usage, = [line.split()[1:] for line in result.stderr.decode().splitlines() if line.startswith("PDF_USAGE ")]
        user, system, peak = map(float, usage)
        require(user > 0 and system > 0 and peak > 0, "Missing resource measurements")
        record.update(sourceBytes=length, omissions=expected, userMs=user, systemMs=system, maxRSSBytes=int(peak))
    return record


def check_parent_exit(host):
    # Keep both Python pipe ends open so neither EOF on stdin nor a broken stdout
    # can explain the idle child's exit. Kill only the freshly spawned test parent.
    with subprocess.Popen([host, "--container", "--report-pid"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as parent:
        try:
            require(select.select([parent.stderr], [], [], 10)[0], "No renderer PID")
            label, pid = parent.stderr.readline().split()
            require(label == b"RENDERER" and int(pid) > 1, "Invalid renderer PID")
            time.sleep(2)
            owner = subprocess.check_output(["ps", "-p", pid.decode(), "-o", "ppid="])
            require(int(owner) == parent.pid and parent.poll() is None, "Renderer exited before control")
            start = time.monotonic()
            parent.kill()
            parent.wait(timeout=5)
            require(select.select([parent.stdout], [], [], 5)[0] and parent.stdout.read(1) == b"",
                    "Renderer retained the output pipe after its parent exited")
            while time.monotonic() - start < 5:
                if subprocess.run(["ps", "-p", pid.decode()], stdout=subprocess.DEVNULL).returncode == 1:
                    return {"parentExitToReapMs": round((time.monotonic() - start) * 1000, 3)}
                time.sleep(0.05)
            raise ValueError("Orphaned renderer")
        finally:
            if parent.poll() is None:
                parent.kill()


class RejectConnection(socketserver.BaseRequestHandler):
    # Close immediately. A prospective HTTPS connection is already a leak.
    def handle(self):
        self.server.connections += 1


def stage_image(preview, port):
    # Keep the shipped CSP. Start the real bundle only after WebKit settles
    # the HTTPS image, so neither Markdown parsing nor a short wait can hide it.
    index = preview / "index.html"
    marker = '<script src="bundle.js"></script>'
    source = index.read_text()
    require(source.count(marker) == 1, "Changed preview bootstrap")
    index.write_text(source.replace(marker, '<script src="challenge.js"></script>'))
    (preview / "challenge.js").write_text("""
const challenge = new Image();
challenge.onerror = () => {
    const script = document.createElement("script");
    script.src = "bundle.js";
    document.body.appendChild(script);
};
challenge.src = "https://127.0.0.1:%d/renderer.png";
""" % port)


def check_offline(host, server):
    server.connections = 0
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        def positive():
            before = server.connections
            subprocess.run([host, "--no-rule-control"], check=True, timeout=30)
            count = server.connections - before
            require(count > 0, "Unfiltered WebKit did not reach the recorder")
            return count

        first = positive()
        pdf = capture(host, True)
        html = capture(host, True, output="html")
        blocked = server.connections - first
        require(blocked == 0, "The isolated renderer contacted the loopback recorder")
        return dict(unfilteredBefore=first, rendererConnections=blocked, unfilteredAfter=positive(),
                    pdf=pdf, html=html)
    finally:
        server.shutdown()
        thread.join()


def check(app, folder, profile, parent_exit=False, server=None, delayed=False):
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
    if server is not None:
        stage_image(contents / "Resources/preview", server.server_address[1])
    if delayed:
        # Only the disposable page changes. Keep both deadlines and the actual
        # signed renderer. The real JS still supplies renderComplete and the DOM.
        with (contents / "Resources/preview/bundle.js").open("a") as bundle:
            bundle.write("""
;(() => {
    const forward = window.PlainsongBridge.receive.bind(window.PlainsongBridge);
    window.PlainsongBridge.receive = message => {
        if (message.name !== "render") return forward(message);
        // Wrong version with the right render ID, or a valid reply after the export deadline.
        const version = message.payload.version;
        if (version === 12) message.payload.version += 1;
        setTimeout(() => forward(message), version === 13 ? 16000 : 2500);
    };
})();
""")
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
    if server is not None:
        series = [check_offline(host, server)]
    elif delayed:
        series = [capture(host, True, output=output, delayed=True) for output in ("html", "pdf")]
        series.append(capture(host, True, output="html", version=12, expected_failure="stale-or-missing-render"))
        series.append(capture(host, True, output="pdf", version=13, expected_failure="timeout"))
    elif parent_exit:
        series = [check_parent_exit(host)]
    elif profile:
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
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--profile", action="store_true")
    mode.add_argument("--parent-exit", action="store_true")
    mode.add_argument("--offline", action="store_true")
    mode.add_argument("--slow-render", action="store_true")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        if options.offline:
            with socketserver.TCPServer(("127.0.0.1", 0), RejectConnection) as recorder:
                receipt = check(options.app.resolve(), Path(temp), False, server=recorder)
        else:
            receipt = check(options.app.resolve(), Path(temp), options.profile, options.parent_exit, delayed=options.slow_render)
        print(json.dumps(receipt, indent=2))
