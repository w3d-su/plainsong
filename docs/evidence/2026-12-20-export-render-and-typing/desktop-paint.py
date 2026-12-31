"""Check the exact dark File menu sample using Poppler and Pillow, independently of PDF text extraction."""

import argparse
from hashlib import sha256
from itertools import groupby
import json
from pathlib import Path
import subprocess
import tempfile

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
    require(width == 800 and gray.getpixel((0, 0)) < 64, "Expected a dark page 800 points wide")
    # The three box edges are brighter than the page and together cover over 450 pixels.
    buf = gray.point([int(i >= 104) for i in range(256)]).tobytes()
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
    require(min(gaps) > 0, "Adjacent diagram edges intersect")
    return dict(width=width, height=height, boxes=count * 3, connectors=connectors, minRowGap=min(gaps),
                topClearance=edges[0][0], bottomClearance=height - 1 - edges[-1][1],
                rgbSHA256=sha256(image.convert("RGB").tobytes()).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pdf", type=Path)
    pdf = parser.parse_args().pdf
    expected = json.loads(Path(__file__).with_name("desktop.json").read_text())["outputs"]["Patched"]["Mermaid-160.pdf"]
    require(sha256(pdf.read_bytes()).hexdigest() == expected["sha256"], "This check is for the recorded sample")
    with tempfile.TemporaryDirectory() as tmp:
        prefix = Path(tmp) / "page"
        subprocess.run(["pdftoppm", "-r", "72", "-png", pdf.resolve(), prefix], check=True)
        pages = sorted(Path(tmp).glob("page-*.png"))
        require(len(pages) == 2, "Unexpected page count")
        output = []
        for path, geometry in zip(pages, expected["labelGeometryByPage"]):
            with Image.open(path) as image:
                require(image.size == (geometry["widthPt"], geometry["heightPt"]), "Unexpected page size")
                output.append(inspect(image, geometry["uniqueTriples"]))
    print(json.dumps(output, indent=2))


if __name__ == "__main__":
    main()
