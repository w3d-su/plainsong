"""Check renderer activation without changing the renderer, menu focus or desktop."""

import argparse
import json
from pathlib import Path
import plistlib
import select
import struct
import subprocess
import tempfile

from diagrams import CHECK, digest, require, stage


def observe(host, watcher, product):
    payload = plistlib.dumps(dict(output=product, version=11, text=CHECK["source"](160).decode(), assets={},
                                 fileKind="markdown", theme="light", lineBreaks="standard"), fmt=plistlib.FMT_BINARY)
    with subprocess.Popen([host, "--container", "--report-pid"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as parent:
        require(select.select([parent.stderr], [], [], 8)[0], "Missing renderer PID")
        subject, pid = parent.stderr.readline().split()
        require(subject == b"RENDERER" and int(pid) > 1, "Unexpected PID reply")
        require(int(subprocess.check_output(["ps", "-p", pid.decode(), "-o", "ppid="])) == parent.pid,
                "Unrelated process")
        with subprocess.Popen([watcher, pid.decode()], stdout=subprocess.PIPE) as monitor:
            out, _ = parent.communicate(struct.pack(">Q", len(payload)) + payload, timeout=180)
            observation, _ = monitor.communicate(timeout=25)
            require(parent.returncode == monitor.returncode == 0, "Renderer or observer failed")
    size, = struct.unpack(">Q", out[:8])
    ready = plistlib.loads(out[8:8 + size])["ready"]
    require(ready["version"] == 11 and ready["bytes"] == len(out) - 8 - size > 0, "Incomplete render")
    known, missing, unexpected = map(int, observation.split())
    return dict(product=product, registered=known, unavailable=missing, unexpected=unexpected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp)
        host, report = stage(path, args.app)
        monitor = path / "ActivationObserver"
        subprocess.run(["xcrun", "swiftc", Path(__file__).with_name("ActivationObserver.swift"),
                        "-o", monitor], check=True)
        rows = [observe(host, monitor, product) for product in ["pdf", "html"]]
        print(json.dumps(dict(renderer=report["renderer"], parent=digest(host), observations=rows), indent=2))
        require(all(item["registered"] > 0 and item["unexpected"] == 0 for item in rows),
                "No registered process or unexpected policy/activation")


if __name__ == "__main__":
    main()
