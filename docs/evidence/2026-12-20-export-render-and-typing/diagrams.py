"""Create a local Mermaid workload or check its File menu outputs. Requires pypdfium2 only for PDF checks."""

import argparse
import hashlib
from pathlib import Path
import re


def require(condition, message):
    if not condition:
        raise ValueError(message)


def source(count):
    fence = chr(96) * 3
    return ("# Delayed diagrams\n\n" + "".join(
        f"{fence}mermaid\ngraph LR\n  A[Input {i}] --> B[Render {i}] --> C[Result {i}]\n{fence}\n\n"
        for i in range(count)
    )).encode("utf-8")


def check_html(path, count):
    html = path.read_text(encoding="utf-8")
    require(html.startswith("<!DOCTYPE html>\n") and html.endswith("</html>\n"), "Incomplete HTML")
    require("<script" not in html.lower() and "file://" not in html.lower(), "Unexpected script or file URL")
    svgs = re.findall(r"<svg\b.*?</svg>", html, re.S)
    require(len(svgs) == html.count("<svg") == count, "Unexpected SVG count")
    for i, svg in enumerate(svgs):
        for key in ("Input", "Render", "Result"):
            require(re.findall(key + r"\s+(\d+)<", svg) == [str(i)], f"Incorrect {key} in diagram {i}")
    print(f"HTML contains {count} ordered SVGs with three labels each")


def check_pdf(path, count):
    import pypdfium2 as pdfium

    raw = path.read_bytes()
    require(raw.startswith(b"%PDF-") and raw.rstrip().endswith(b"%%EOF"), "Incomplete PDF")
    pattern = re.compile(r"Input\s*(\d+)\s+Render\s*(\d+)\s+Result\s*(\d+)")
    n = 0
    with pdfium.PdfDocument(path) as document:
        for number, page in enumerate(document, start=1):
            width, height = page.get_size()
            first = n
            prior_bottom = height
            margins = []
            text_page = page.get_textpage()
            text = text_page.get_text_range(0, text_page.count_chars())
            require(text == text_page.get_text_bounded() and len(text) == text_page.count_chars(),
                    f"Unexpected text indexing on page {number}")
            for row in pattern.finditer(text):
                require(list(map(int, row.groups())) == [n, n, n], f"Wrong label in row {n}")
                boxes = [text_page.get_charbox(i) for i in range(*row.span()) if text[i].isalnum()]
                left = min(b[0] for b in boxes)
                right = max(b[2] for b in boxes)
                bottom = min(b[1] for b in boxes)
                top = max(b[3] for b in boxes)
                require(0 < left < right < width and 0 < bottom < top < prior_bottom,
                        f"Text rows overlap or exceed page bounds at row {n}")
                margins.extend([left, width - right, bottom, height - top])
                prior_bottom = bottom
                n += 1
            require(n > first and all(text.count(key + " ") == n - first for key in ("Input", "Render", "Result")),
                    f"Incomplete or missing rows on page {number}")
            print(f"PDF page {number} measures {width:g} × {height:g} pt, rows {first}–{n - 1}, "
                  f"minimum text clearance {min(margins):.3f} pt")
            text_page.close()
            page.close()
    require(n == count, f"Expected {count} diagram rows, found {n}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("create", "check"))
    parser.add_argument("directory", type=Path)
    parser.add_argument("--count", type=int, default=160, choices=(40, 80, 160))
    args = parser.parse_args()
    path = args.directory / f"Mermaid-{args.count}.md"
    content = source(args.count)
    if args.action == "create":
        args.directory.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as handle:
            handle.write(content)
    else:
        require(path.read_bytes() == content, "Source changed")
        check_html(path.with_suffix(".html"), args.count)
        check_pdf(path.with_suffix(".pdf"), args.count)
    print(path.name, len(content), hashlib.sha256(content).hexdigest())


if __name__ == "__main__":
    main()
