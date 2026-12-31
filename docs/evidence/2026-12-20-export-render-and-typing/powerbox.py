"""Make the small local-only Powerbox fixture and check the two files saved by the app."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import struct
import zlib


SOURCE = b"""# Powerbox 396

Direct

![Red direct](media/direct.png)

Linked

![Green linked](legal.png)

Outside

![Blue blocked](escape.png)
"""
COLORS = [(235, 21, 24), (12, 200, 32), (12, 30, 230)]


def png(rgb):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    header = struct.pack(">IIBBBBB", 112, 64, 8, 2, 0, 0, 0)
    pixels = (b"\0" + bytes(rgb) * 112) * 64
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b"")


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def create(root):
    require(root.is_dir() and not any(root.iterdir()), "Pass an empty, new directory")
    workspace = root / "ReviewFolder"
    media = workspace / "media"
    media.mkdir(parents=True)
    (workspace / "Powerbox.md").write_bytes(SOURCE)
    (media / "direct.png").write_bytes(png(COLORS[0]))
    (media / "allowed.png").write_bytes(png(COLORS[1]))
    (root / "outside.png").write_bytes(png(COLORS[2]))
    (workspace / "legal.png").symlink_to("media/allowed.png")
    (workspace / "escape.png").symlink_to("../outside.png")
    print(workspace)


def check(root, destination):
    import pypdfium2 as pdfium

    workspace = root / "ReviewFolder"
    require((workspace / "Powerbox.md").read_bytes() == SOURCE, "Source changed")
    direct, allowed, blocked = (workspace / "media/direct.png", workspace / "legal.png", workspace / "escape.png")
    require(allowed.is_symlink() and allowed.resolve() == workspace / "media/allowed.png", "Broken allowed link")
    require(blocked.is_symlink() and blocked.resolve() == root / "outside.png", "Broken escape link")
    data = [file.read_bytes() for file in (direct, allowed, blocked)]
    files = [destination / f"Powerbox.{extension}" for extension in ("html", "pdf")]
    html = files[0].read_text(encoding="utf-8")
    uris = re.findall(r'<img\b[^>]*?\bsrc="data:image/png;base64,([^"]+)"', html)
    require([base64.b64decode(uri, validate=True) for uri in uris] == data[:2], "Unexpected PNG data or order")
    require(html.count('<img ') == 2 and html.count('aria-label="Blue blocked"') == 1, "Wrong image count")
    require('aria-label="Blue blocked">Blue blocked</span>' in html, "Missing accessible placeholder")
    # The successful images can retain their relative Markdown spelling in inert
    # data-plainsong-original-src metadata. No src may refer to a file or a network URL.
    require(not any(path in html for path in (
        "escape.png", "outside.png", str(root), base64.b64encode(data[2]).decode()
    )), "Unexpected path or blocked bytes")
    with pdfium.PdfDocument(files[1]) as pdf:
        require(len(pdf) == 1, "Unexpected page count")
        page = pdf[0]
        content = page.get_textpage().get_text_bounded().splitlines()
        require(content == ["Powerbox 396", "Direct", "Linked", "Outside", "Blue blocked"], "Wrong PDF text")
        image = page.render(scale=2).to_pil().convert("RGB")
        counts = {color: count for count, color in image.getcolors(image.width * image.height)}
        pixels = [counts.get(color, 0) for color in COLORS]
        require(min(pixels[:2]) > 24000 and pixels[2] == 0, "Unexpected PDF image colors")
    return {
        "files": {p.name: {"bytes": p.stat().st_size, "sha256": hashlib.sha256(p.read_bytes()).hexdigest()} for p in files},
        "matchedPNGs": [hashlib.sha256(item).hexdigest() for item in data[:2]],
        "inertOriginalSources": re.findall(r'data-plainsong-original-src="([^"]+)"', html),
        "htmlBlockedPlaceholders": 1, "pdfText": content, "pdfPixelsAt2xRedGreenBlue": pixels,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["create", "check"])
    parser.add_argument("root", type=Path)
    parser.add_argument("--destination", type=Path)
    args = parser.parse_args()
    root = args.root.resolve()
    if args.mode == "create":
        create(root)
    else:
        print(json.dumps(check(root, args.destination or root / "ReviewFolder"), indent=2))
