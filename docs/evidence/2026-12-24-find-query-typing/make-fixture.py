#!/usr/bin/env python3
"""make-fixture.py <work folder>: writes post.md, a synthetic Chinese post of 35 sections and 20 KB."""
import sys

BLOCKS = [
    "## 第 {} 節\u3000為什麼要寫部落格",
    "每天早上我會先把昨天的草稿讀過一遍，再決定今天要從哪裡開始寫。寫作其實是一種整理思緒的方法，**重要的事情**會在重寫的過程中慢慢浮現，而不是第一次就寫得完整。",
    "如果你對工具有興趣，可以參考[這篇介紹](https://example.com/post-{})，裡面提到 `git`、`make` 與其他常用的指令。",
    "- 先寫大綱，再補細節\n- 每段只講一件事",
    '```swift\nlet title = "文章"\nprint(title.count)\n```',
    "> 寫作不是把想好的東西抄下來。",
]

post = "---\ntitle: 在台北寫作的一年\ndate: 2026-12-01\ntags: [寫作, 生活]\n---\n\n# 在台北寫作的一年\n\n"
for section in range(1, 36):
    post += "\n\n".join(block.format(section) for block in BLOCKS) + "\n\n"
with open(f"{sys.argv[1]}/post.md", "w", encoding="utf-8", newline="") as file:
    file.write(post)
