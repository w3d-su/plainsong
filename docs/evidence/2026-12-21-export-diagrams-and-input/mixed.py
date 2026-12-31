"""Use the real sandboxed renderer with duplicate blocks, eviction and a syntax failure."""
import argparse
from hashlib import sha256
from html.parser import HTMLParser
import json
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import tempfile
import time

import pypdfium2 as pdfium

from diagrams import stage, require


COUNT = 129


def source():
    valid = "flowchart LR\n  A[AlphaStart] --> B[BravoEnd]\n"
    invalid = "flowchart LR\n  A[Broken\n"
    return "# BatchStart\n\n" + "".join(
        f"\x60\x60\x60mermaid\n{invalid if n == 64 else valid}\x60\x60\x60\n\n"
        for n in range(COUNT)) + "BatchEnd\n"


class Inspect(HTMLParser):
    def __init__(self):
        super().__init__()
        self.roots = []
        self.results = []

    def handle_starttag(self, tag, attrs):
        fields = dict(attrs)
        if tag == "svg":
            self.roots.append(fields.get("id"))
        names = set(fields.get("class", "").split())
        if "mermaid-rendered" in names:
            require("mermaid-pending" not in names, "Pending diagram at capture")
            self.results.append("error" if "mermaid-error" in names else "diagram")


def run(host, directory, kind, product):
    text = source()
    data = plistlib.dumps(dict(output=product, version=14, text=text, assets={}, fileKind=kind,
                               theme="light", lineBreaks="standard"), fmt=plistlib.FMT_BINARY)
    start = time.monotonic()
    job = subprocess.run([host, "--container"], input=struct.pack(">Q", len(data)) + data,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, timeout=90)
    elapsed = time.monotonic() - start
    size, = struct.unpack(">Q", job.stdout[:8])
    message = plistlib.loads(job.stdout[8:8 + size])
    body = job.stdout[8 + size:]
    require("ready" in message, "Unexpected renderer response " + str(message)[:150])
    reply = message["ready"]
    require(reply["version"] == 14 and reply["bytes"] == len(body) and reply["omissions"] == 0, "Bad reply")
    path = directory / f"batch-{kind}.{product}"
    path.write_bytes(body)
    row = dict(kind=kind, product=product, bytes=len(body), elapsedSeconds=round(elapsed, 3),
               sha256=sha256(body).hexdigest())
    if product == "html":
        html = body.decode()
        page = Inspect()
        page.feed(html)
        require(page.results == ["diagram"] * 64 + ["error"] + ["diagram"] * 64, "Missing error or diagram")
        require(len(page.roots) == len(set(page.roots)) == 128 and all(page.roots), "Duplicate or missing roots")
        require("<script" not in html.lower() and "file://" not in html.lower(), "Unexpected script or URL")
        row.update(uniqueRoots=len(page.roots), errorIndex=page.results.index("error"))
    else:
        pages = []
        with pdfium.PdfDocument(path) as pdf:
            for page in pdf:
                reader = page.get_textpage()
                pages.append(reader.get_text_bounded())
                reader.close()
                page.close()
        joined = re.sub(r"\s+", "", "".join(pages))
        labels = re.findall("AlphaStart|BravoEnd", joined)
        require(labels == ["AlphaStart", "BravoEnd"] * 128, "Wrong repeated PDF labels")
        require("Broken" in joined and "BatchStart" in joined and "BatchEnd" in joined, "Lost error or text")
        row.update(pages=len(pages), labels=len(labels))
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True)
    with tempfile.TemporaryDirectory() as tmp:
        host, result = stage(Path(tmp), args.app)
        result["fixture"] = sha256(source().encode()).hexdigest()
        result["runs"] = []
        for kind in ("markdown", "mdx"):
            for fmt in ("html", "pdf"):
                row = run(host, args.output, kind, fmt)
                print(row)
                result["runs"].append(row)
        print("Complete")
        (args.output / "report.json").write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
