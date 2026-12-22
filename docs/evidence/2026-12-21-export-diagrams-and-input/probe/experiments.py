"""Replay the recorded timing experiment on the isolated pre-fix build made by prepare.sh."""

import argparse
import gzip
from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import struct
import subprocess
import tempfile
import time

import base

HERE = Path(__file__).resolve().parent
SOURCE = runpy.run_path(str(HERE.parents[1] / "2026-12-20-export-render-and-typing/diagrams.py"))["source"]
RECEIVER = b"window.PlainsongBridge={receive(e){Hk(e)}}"


def configure(host, meter, case):
    preview = Path("App/Resources/preview")
    destination = host.parents[1] / "Resources/preview"
    bundle = (preview / "bundle.js").read_bytes()
    base.require(bundle.count(RECEIVER) == 1, "Use only the pinned pre-fix bundle")
    if case.get("awaited"):
        bundle = bundle.replace(RECEIVER, RECEIVER.replace(b"{Hk(e)", b"{return Hk(e)"))
    (destination / "bundle.js").write_bytes(bundle)
    script = meter.read_text().replace("METER", json.dumps(case["meter"]))
    script = script.replace("MODE", json.dumps(case["mode"])).replace("CHUNK", str(case["chunk"]))
    (destination / "mermaid.js").write_bytes((preview / "mermaid.js").read_bytes() + b"\n" + script.encode())
    subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", host.parents[3] / "parent.plist",
                    host.parents[2]], check=True)
    subprocess.run(["codesign", "--verify", "--strict", "--deep", host.parents[2]], check=True)


def capture(host, case):
    count = case["count"]
    src = SOURCE(count)
    packet = plistlib.dumps(dict(output=case["product"], text=src.decode(), version=11, fileKind="markdown",
                                  theme=case["theme"], lineBreaks="standard", assets={}), fmt=plistlib.FMT_BINARY)
    start = time.monotonic()
    proc = subprocess.run([host, "--container", "--profile"], input=struct.pack(">Q", len(packet)) + packet,
                          capture_output=True, check=True, timeout=120)
    elapsed = time.monotonic() - start
    raw = proc.stderr.decode()
    marks = {m[1]: int(m[2]) for m in re.finditer(r"^PHASE396 (\w+) (\d+)$", raw, re.M)}
    events = [(json.loads(m[1]), (int(m[2]) - marks["renderStart"]) / 1e6)
              for m in re.finditer(r"^JS396 (.*) (\d+)$", raw, re.M)]
    size, = struct.unpack(">Q", proc.stdout[:8])
    message = plistlib.loads(proc.stdout[8:8 + size])
    body = proc.stdout[8 + size:]
    details = {}
    if "ready" in message:
        ready = message["ready"]
        base.require(ready["version"] == 11 and ready["bytes"] == len(body) and ready["omissions"] == 0, "Bad reply")
        details = base.check_body(body, case["product"], count)
        details["artifactSHA256"] = sha256(body).hexdigest()
    else:
        base.require(message == {"renderFailed": {"_0": "timeout"}} and not body, "Unexpected failure")
    times = {key: round((marks[key + "End"] - marks[key + "Start"]) / 1e9, 6)
             for key in ("render", "barrier", "capture") if key + "End" in marks}
    fields = {k: case[k] for k in ("awaited", "mode", "chunk", "count", "product", "theme", "meter") if k in case}
    return dict(**fields, load=os.getloadavg()[0], timings=times, total=elapsed, reply=message, js=events, **details)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("series", choices=["first", "crossed", "second"])
    parser.add_argument("renderer", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    base.require(not args.destination.exists(), "Refusing to overwrite a result")
    first = args.series == "first"
    meter = HERE / ("meter-first.js" if first else "meter.js")
    recorded = json.loads(gzip.decompress((HERE / f"{args.series}.json.gz").read_bytes()))
    preview = Path("App/Resources/preview")
    result = dict(renderer=base.digest(args.renderer), bundle=base.digest(preview / "bundle.js"),
                  mermaid=base.digest(preview / "mermaid.js"), probe=base.digest(meter), runs=[])
    for name in ("bundle", "mermaid", "probe"):
        base.require(result[name] == recorded[name], f"Changed {name}")
    with tempfile.TemporaryDirectory() as tmp:
        host = base.setup(Path(tmp), args.renderer)
        for case in recorded["runs"]:
            configure(host, meter, case)
            row = capture(host, case)
            result["runs"].append(row)
            args.destination.write_text(json.dumps(result, indent=1) + "\n")
            print(len(result["runs"]), row["mode"], row["count"], list(row["reply"]), row["timings"], flush=True)


if __name__ == "__main__":
    main()
