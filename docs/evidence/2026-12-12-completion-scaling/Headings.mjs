import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const variants = await Promise.all(process.argv.slice(2, 4).map((path) => import(pathToFileURL(path))));
assert.equal(variants.length, 2);

for (const [name, headings] of [
  ["unique", Array.from({ length: 4096 }, (_, index) => `title-${index}`)],
  ["collisions", Array.from({ length: 4096 }, (_, index) => ["title", "title-1", "title-1-1", "title-2", "title"][index % 5])],
  ["repeated", Array(4096).fill("title")],
]) {
  let reference;
  for (const version of [0, 1, 1, 0, 0, 1, 1, 0]) {
    const slugs = new variants[version].HeadingSlugAllocator();
    const start = performance.now();
    const result = headings.map((base) => slugs.next(base));
    const elapsed = performance.now() - start;
    reference ??= result;
    assert.deepEqual(result, reference);
    assert.equal(new Set(result).size, headings.length);
    console.log(`${name}\t${version}\t${elapsed}`);
  }
}

if (process.argv[4]) {
  const parts = ["", "section", "section-1", "a", "A", "a-1", "a-2", "a-1-1",
    "123", "É", "E\u0301", "İ", "Σ", "ΟΣ", "한국어", "日本語", "臺灣",
    "खींचना", "اللغة", "שלום", "สวัสดี", "🤝", "🧑🏽‍💻", "µ", "𠮷",
    "—", "_", "-", "?!", "   ", "\t", "\u00a0", "a\uFEFFb", "a\u0085b", "a\u200Bb", "a\u2028b"];
  const titles = parts.flatMap((left) => parts.flatMap((right) =>
    ["", " ", "-"].map((separator) => left + separator + right)));
  const anchors = JSON.parse(execFileSync(process.argv[4], ["--anchors"], { input: JSON.stringify(titles) }));
  for (const variant of variants) {
    const children = titles.map((value, index) => ({
      type: "element", tagName: `h${index % 6 + 1}`, children: [{ type: "text", value }],
    }));
    variant.rehypeHeadingAnchors()({ type: "root", children }, { data: {} });
    assert.equal(anchors.length, children.length);
    children.forEach((heading, index) => {
      assert.equal(anchors[index], "#" + heading.properties.id.slice(variant.headingIDPrefix.length), titles[index]);
    });
  }
  console.error(`${titles.length} headings matched in both previews and Swift`);
}
