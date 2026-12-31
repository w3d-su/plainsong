"""Count renderer asset requests in a sandbox, outside the measured timing run.

Supply a distinct valid two-color PNG for each resolved path over the real channel.
The fixture never reads a user's workspace. The simulated transport cap closes the
pipe before supplying a byte beyond 256 MiB, as the app's separate budget tests do.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import plistlib
import re
import pypdfium2 as pdfium
import pypdfium2.raw as raw
import struct
import subprocess
import tempfile
import threading
import time
from urllib.parse import unquote, urljoin, urlparse
import zlib

from diagrams import stage, require

MIB = 1024 ** 2


def png(index, size):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    signature = bytes.fromhex("89504e470d0a1a0a")
    start = signature + chunk(b"IHDR", struct.pack(">IIBBBBB", 24, 24, 8, 2, 0, 0, 0))
    scanline = b"\x00" + bytes([index, 34, 181]) * 12 + bytes([198, 42, 22]) * 12
    end = chunk(b"IDAT", zlib.compress(scanline * 24)) + chunk(b"IEND", b"")
    body = start + chunk(b"psNg", bytes(size - len(start + end) - 12)) + end
    require(len(body) == size, "Incorrect source size")
    return body


def frame(stream, obj):
    data = plistlib.dumps(obj, fmt=plistlib.FMT_BINARY)
    stream.write(struct.pack(">Q", len(data)))
    stream.write(data)
    stream.flush()


def read(stream):
    length, = struct.unpack(">Q", stream.read(8))
    require(0 < length <= MIB, "Unlimited control message")
    return plistlib.loads(stream.read(length))


def fileurl(loc):
    return dict(relative=loc.as_uri())


def inspect(output, product):
    if product == "html":
        require(output.startswith(b"<!DOCTYPE html>\n") and b"asset://" not in output
                and b"plainsong-root=" not in output, "Not a standalone HTML file")
        return dict(images=output.count(b'src="data:image/png;base64,'),
                    placeholders=output.count(b'aria-label="Export image size limit"'))
    text, images = [], 0
    with pdfium.PdfDocument(output) as pdf:
        for page in pdf:
            images += sum(1 for _ in page.get_objects(filter=[raw.FPDF_PAGEOBJ_IMAGE], max_depth=32))
            reader = page.get_textpage()
            text.append(reader.get_text_bounded())
            reader.close()
            page.close()
    return dict(images=images, placeholders=re.sub(r"\s+", "", "".join(text)).count("Exportimagesizelimit"))


def run(host, product, count, size):
    root = host.parents[1] / "Resources/preview"
    files = {f"picture-{i}.png": i for i in range(count)}
    markdown = "# Images\n\n" + "\n\n".join(f"![photo {i}]({name})" for name, i in files.items()) + "\n"
    request = dict(output=product, version=11, text=markdown, fileURL=fileurl(root / "source.md"),
                   fileKind="markdown", theme="light", lineBreaks="standard",
                   assets=dict(allowedRoot=fileurl(root), baseDir=""))
    started = time.monotonic()
    observations = []
    with subprocess.Popen([host, "--container"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as p:
        timer = threading.Timer(180, p.kill)
        timer.start()
        try:
            frame(p.stdin, request)
            while True:
                packet = read(p.stdout)
                if "asset" not in packet:
                    break
                url = packet["asset"]["_0"]
                uri = urljoin(url.get("base", {}).get("relative", ""), url["relative"])
                loc = Path(unquote(urlparse(uri).path))
                if not (urlparse(uri).scheme == "file" and loc.parent.resolve() == root.resolve() and loc.name in files):
                    raise ValueError(f"Unexpected synthetic asset path {url} (fixture {root})")
                observations.append(files[loc.name])
                if len(observations) * size > 256 * MIB:
                    packet = dict(limit="imageTransferLimit")
                    break
                frame(p.stdin, dict(image=dict(_0=url, _1=png(files[loc.name], size))))
            if "ready" in packet:
                header = packet["ready"]
                require(header["version"] == 11, "Stale output")
                output = p.stdout.read(header["bytes"])
                require(len(output) == header["bytes"] and p.stdout.read(1) == b"", "Incomplete output")
                detail = inspect(output, product)
                require(detail["images"] == count - header["omissions"] and
                        detail["placeholders"] == header["omissions"] == max(count - 4, 0),
                        f"Unexpected {product} output {detail}, omissions {header['omissions']}")
                result = dict(outcome="ready", bytes=len(output), omissions=header["omissions"],
                              checksum=sha256(output).hexdigest(), **detail)
            elif "limit" in packet:
                result = dict(outcome=packet["limit"], bytes=0)
                p.terminate()
            else:
                raise ValueError(str(list(packet.items()))[:100])
        finally:
            timer.cancel()
            p.stdin.close()
            p.stdout.close()
            if p.poll() is None and "result" not in locals():
                p.terminate()
            status = p.wait(timeout=6)
    if result["outcome"] == "ready":
        require(status == 0, "Abnormal renderer exit")
    return dict(product=product, count=count, imageBytes=size, totalDistinct=count * size,
                requests=observations, byAsset=sorted(Counter(observations).values()),
                transferBytes=min(256 * MIB, len(observations) * size),
                elapsedSeconds=round(time.monotonic() - started, 3), **result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--original", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        host, proof = stage(Path(tmp).resolve(), args.app.resolve())
        results = []
        sizes = [(2, 256), (16, 8 * MIB), (17, 8 * MIB)]
        if not args.original:
            sizes.append((33, 8 * MIB))
        for count, size in sizes:
            for product in ("html", "pdf"):
                r = run(host, product, count, size)
                if args.original:
                    capped = count == 17
                    expected = 33 if capped else count * 2
                else:
                    capped = count == 33
                    expected = count
                    require(r["byAsset"] == [1] * count, "Repeated or missing asset")
                require(len(r["requests"]) == expected, "Unexpected request count")
                require(r["outcome"] == ("imageTransferLimit" if capped else "ready"), "Unexpected cap")
                results.append(r)
                print(product, count, r["outcome"], len(r["requests"]), r.get("omissions"), r["elapsedSeconds"],
                      flush=True)
        args.out.write_text(json.dumps(dict(inputs=proof, cases=results), indent=2) + "\n")


if __name__ == "__main__":
    main()
