#!/usr/bin/env python3
"""make-fixture.py <work folder>: writes post.md (35 sections, 20 KB) and folder/ (200 posts of 20 KB and 212 small images).

Everything is synthetic. A fixed seed makes every run produce the same bytes.
"""
import os, random, struct, sys, zlib

PARAGRAPH = "每天早上我會先把昨天的草稿讀過一遍，再決定今天要從哪裡開始寫。寫作其實是一種整理思緒的方法，**重要的事情**會在重寫的過程中慢慢浮現，而不是第一次就寫得完整。"
LINK = "如果你對工具有興趣，可以參考[這篇介紹](https://example.com/post-{})，裡面提到 `git`、`make` 與其他常用的指令。"
LIST = "- 先寫大綱，再補細節\n- 每段只講一件事"
CODE = '```swift\nlet title = "文章"\nprint(title.count)\n```'
QUOTE = "> 寫作不是把想好的東西抄下來。"
HEADING = "## 第 {} 節\u3000為什麼要寫部落格"
MATTER = "---\ntitle: {}\ndate: {}\ntags: [{}]\n---\n\n"


def png(width, height, color):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + bytes(color) * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as file:
        file.write(data if isinstance(data, bytes) else data.encode())


work = sys.argv[1]
post = MATTER.format("在台北寫作的一年", "2026-12-01", "寫作, 生活") + "# 在台北寫作的一年\n\n"
for n in range(1, 36):
    post += "\n\n".join([HEADING.format(n), PARAGRAPH, LINK.format(n), LIST, CODE, QUOTE]) + "\n\n"
write(f"{work}/post.md", post)

pick = random.Random(20261223)
for number in range(200):
    year, slot = 2019 + number // 25, number % 25
    text = MATTER.format(f"第 {number + 1} 篇", f"{year}-{slot % 12 + 1:02d}-10", "筆記, 部落格")
    while len(text.encode()) < 20000:
        block = [PARAGRAPH, LINK, LIST, CODE, QUOTE, HEADING][int(pick.random() * 6)]
        text += (block.format(int(pick.random() * 40) + 1) if block in (LINK, HEADING) else block) + "\n\n"
    write(f"{work}/folder/content/posts/{year}/{year}-{slot:02d}-文章.md", text)
    write(f"{work}/folder/public/images/{year}/{slot:02d}.png", png(64, 40, (number, 255 - number, 120)))
for number in range(12):
    write(f"{work}/folder/assets/picture-{number + 1}.png", png(640, 400, (20 * number, 90, 200)))
