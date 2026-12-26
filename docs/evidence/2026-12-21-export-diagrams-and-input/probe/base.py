"""Observe native renderer waits in a disposable Release checkout. Run from the checkout root."""

from hashlib import sha256
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

import pypdfium2 as pdfium


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def setup(root, renderer):
    contents = root / "PDFProbeParent.app/Contents"
    host = contents / "MacOS/PDFProbeParent"
    host.parent.mkdir(parents=True)
    info = dict(CFBundleIdentifier="app.plainsong.editor.pdfprobeparent", CFBundleExecutable=host.name,
                CFBundleVersion="1", CFBundlePackageType="APPL", LSBackgroundOnly=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    preview = Path("App/Resources/preview")
    shutil.copytree(preview, contents / "Resources/preview")
    child = host.with_name("PlainsongPDFRenderer")
    shutil.copy2(renderer, child)
    parent = Path("docs/evidence/2026-12-15-pdf-export-input/ProbeHost.swift")
    subprocess.run(["xcrun", "swiftc", parent, "-o", host], check=True)
    rights = root / "parent.plist"
    rights.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True, "com.apple.security.network.client": True}))
    subprocess.run(["codesign", "--sign", "-", "--entitlements", rights, contents.parent], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", contents.parent], check=True)
    require(digest(renderer) == digest(child), "Renderer changed")
    require(all(digest(contents / "Resources/preview" / item.name) == digest(item)
                for item in preview.iterdir() if item.is_file()), "Page changed")
    return host


def check_body(body, product, count):
    if product == "html":
        text = body.decode()
        require(text.startswith("<!DOCTYPE html>\n") and text.endswith("</html>\n") and
                text.count("<svg") == count, "Incomplete HTML")
        require(all(f"Result {i}<" in text for i in range(count)), "Missing HTML labels")
        return {"svgCount": count}
    parts = []
    with pdfium.PdfDocument(body) as document:
        for page in document:
            view = page.get_textpage()
            parts.append(view.get_text_bounded())
            view.close()
            page.close()
    labels = re.findall(r"Result\s*(\d+)", "\n".join(parts))
    require(labels == list(map(str, range(count))), "Missing PDF labels")
    return {"orderedResultLabels": count, "pages": len(parts)}
