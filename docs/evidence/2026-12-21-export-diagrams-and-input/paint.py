"""Independently check every rendered node and edge with Poppler. Check text with PDFium."""

import argparse
from hashlib import sha256
from itertools import groupby
import json
from pathlib import Path
import subprocess
import tempfile

import pypdfium2 as pdfium

from PIL import Image


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def spans(values):
    return [(indices[0], indices[-1]) for present, group in groupby(range(len(values)), values.__getitem__)
            if present and (indices := list(group))]


def inspect(image, count):
    gray = image.convert("L")
    width, height = gray.size
    require(width == 800, "Unexpected page width")
    background = gray.getpixel((0, 0))
    require(background < 64 or background == 255, "Unexpected theme")
    # Three box edges exceed 450 pixels. Mask out backgrounds and pale node fills.
    buf = gray.point([int(abs(i - background) >= 65) for i in range(256)]).tobytes()
    lines = [buf[i:i + width] for i in range(0, len(buf), width)]
    edges = spans([line.count(1) > 450 for line in lines])
    require(len(edges) == count * 2, "Missing or extra horizontal edges")
    require(edges[0][0] > 0 and edges[-1][1] < height - 1, "Diagram touches a page edge")
    gaps = []
    connectors = 0
    for i in range(0, len(edges), 2):
        top, bottom = edges[i:i + 2]
        if i:
            gaps.append(top[0] - edges[i - 1][1] - 1)
        boxes = [s for s in spans(lines[top[0]]) if s[1] - s[0] > 50]
        lower = [s for s in spans(lines[bottom[1]]) if s[1] - s[0] > 50]
        require(len(boxes) == 3 and boxes == lower, "Unpaired node edges")
        for left, right in zip(boxes, boxes[1:]):
            # Ignore the two pixels beside each vertical edge.
            first, end = left[1] + 3, right[0] - 2
            require(end - first > 50 and any(all(line[first:end]) for line in lines[top[1] + 1:bottom[0]]),
                    "Missing horizontal connector")
            connectors += 1
    require(min(gaps, default=height) > 0, "Adjacent diagram edges intersect")
    return dict(width=width, height=height, boxes=count * 3, connectors=connectors, minRowGap=min(gaps, default=height),
                topClearance=edges[0][0], bottomClearance=height - 1 - edges[-1][1],
                rgbSHA256=sha256(image.convert("RGB").tobytes()).hexdigest())


def pages_for(pdf):
    import re

    with tempfile.TemporaryDirectory() as tmp, pdfium.PdfDocument(pdf) as document:
        prefix = Path(tmp) / "page"
        subprocess.run(["pdftoppm", "-r", "72", "-png", pdf.resolve(), prefix], check=True)
        pages = sorted(Path(tmp).glob("page-*.png"))
        require(len(document) == len(pages) > 0, "Unexpected page count")
        output = []
        for file, page in zip(pages, document):
            text = page.get_textpage()
            count = len(re.findall(r"Result\s*\d+", text.get_text_bounded()))
            with Image.open(file) as image:
                require(image.size == page.get_size(), "Unexpected page size")
                output.append(inspect(image, count))
            text.close()
            page.close()
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    data = json.loads((args.directory / "report.json").read_text())
    output = []
    for idx, run in enumerate(data["runs"], 1):
        if run["product"] != "pdf":
            continue
        n = run["diagrams"]
        pdf = args.directory / f"{idx:02d}-{run['theme']}/Mermaid-{n}.pdf"
        require(sha256(pdf.read_bytes()).hexdigest() == run["artifactSHA256"], "Sample changed")
        pages = pages_for(pdf)
        require(sum(p["boxes"] for p in pages) == n * 3, "Node count")
        require(sum(p["connectors"] for p in pages) == n * 2, "Connector count")
        output.append(dict(case=idx, theme=run["theme"], diagrams=n, pages=pages))
    require(output, "No PDF samples")
    print(json.dumps(output, indent=2))


if __name__ == "__main__":
    main()
