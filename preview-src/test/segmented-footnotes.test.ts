import { describe, expect, it } from "vitest";
import perf100 from "../../Fixtures/perf-100kb.md?raw";
import { highlightCodeBlocks, registerHighlightLanguages } from "../src/code-highlight";
import { patchMarkdownSegments } from "../src/dom-patch";
import { hydrateMathSlots, PreviewMathSlots } from "../src/math";
import { SegmentedRenderer } from "../src/segmented-render";
import { coarse, expectEquivalent, finest, whole } from "./segmented-render-helpers";

/** Blocks that call and define a few labels, alone and inside other constructs. */
const blocks = [
  "Plain words.",
  "First[^1] and again[^1].",
  "Other[^b] **bold[^1]** and [link[^b]](/u).",
  "# Heading",
  "## Heading[^1]",
  "- item[^b]\n- [ ] task",
  "> quoted[^1]",
  "| a |\n|---|\n| cell[^b] |",
  "$x$ inline[^c]",
  "`[^1]` and \\[^1] and [^none]",
  "```js\n[^1]: code\n```",
  "[ref]: /u",
  "[^1]: Short note.",
  "[^1]: The second definition loses.",
  "[^b]: Note with [ref], a call[^c] and\nlazy text.\n\n    Another paragraph[^1].",
  "[^c]:\n    # Heading\n\n    $$\n    y\n    $$",
  "[^c]:\n    ```\n    open",
  "  [^B]: - list\n    - [ ] task",
  "[^1]: One.\n[^b]: Two.",
  "> [^c]: nested",
];
const mdxBlocks = ["<Card>\n\nInside[^1].\n\n</Card>", "{1}", 'import A from "a"', "export const a = 1"];

function random(seed: number): (limit: number) => number {
  let state = seed;
  return (limit) => {
    state = (Math.imul(state, 1_103_515_245) + 12_345) & 0x7fffffff;
    return Math.floor((state / 0x80000000) * limit);
  };
}

/** Documents that differ from the one before by one block that was added, removed or changed. */
function* edits(kind: "md" | "mdx", seed: number, count: number): Generator<string> {
  const below = random(seed),
    all = kind === "md" ? blocks : [...blocks, ...mdxBlocks],
    block = () => all[below(all.length)]!;
  const document = Array.from({ length: 4 + below(8) }, block);
  for (let i = 0; i < count; i += 1) {
    yield `${document.join("\n\n")}\n`;
    const at = below(document.length);
    if (below(3) === 0 && document.length > 2) document.splice(at, 1);
    else if (below(2) === 0) document.splice(at, 0, block());
    else document[at] = below(2) === 0 ? block() : `${document[at]!} more`;
  }
}

describe("footnotes in segments", () => {
  it.each(["md", "mdx"] as const)("equals a whole %s render after every edit", async (kind) => {
    let segmented = 0;
    for (let seed = 1; seed <= 40; seed += 1) {
      const renderer = new SegmentedRenderer(kind, seed % 2 ? finest : coarse);
      for (const text of edits(kind, seed, 12)) {
        await expectEquivalent(renderer, kind, text, `seed ${seed}`);
        if (renderer.assembledSegmentCount > 1 && text.includes("]: ")) segmented += 1;
      }
    }
    expect(segmented).toBeGreaterThan(100);
  });

  it("renders only the edited segment of a document with footnotes", async () => {
    const text = `Early[^1] and[^2].\n\n${perf100}\nLate[^1].\n\n[^1]: One.\n\n[^2]: Two.\n`,
      renderer = new SegmentedRenderer("md");
    await expectEquivalent(renderer, "md", text, "first");
    expect(renderer.assembledSegmentCount).toBeGreaterThan(20);
    // The labels are guessed, so nothing renders twice.
    expect(renderer.renderedSegmentCount).toBeLessThanOrEqual(renderer.assembledSegmentCount);
    const middle = text.indexOf("\n\n", text.length / 2);
    await expectEquivalent(renderer, "md", `${text.slice(0, middle)} x${text.slice(middle)}`, "body edited");
    expect(renderer.renderedSegmentCount).toBe(1);
    await expectEquivalent(renderer, "md", text.replace("One.", "Changed."), "note edited");
    expect(renderer.renderedSegmentCount).toBeLessThanOrEqual(2);
    await expectEquivalent(renderer, "md", text.replace("Early[^1] and[^2]", "Early[^2] and[^1]"), "renumbered");
    await expectEquivalent(renderer, "md", perf100, "footnotes removed");
  });

  it.each([
    ["a byte order mark", "\uFEFFx[^1][^2]\n\n[^1]: one\n\n    more\n[^2]: two\n# Heading\n"],
    ["a list-like note after a line of text", "Call[^1] text\n[^1]: 2019. Smith et al.\n"],
    ["an empty item after a link definition", "Call[^1]\n\n[r]: /u\n[^1]: -\n\nEnd [r].\n"],
    ["a list in a list after a line of text", "Call[^1] text\n[^1]: - 2019. Smith et al.\n"],
    ["a list-like note after an ideographic space", "x[^1]\n\u3000\n[^1]: 2019. Smith et al.\n"],
    ["list-like notes one after another", "x[^1][^2]\n\n[^1]: 2018. A\n[^2]: 2019. B\n"],
    ["a call that no definition can match", "Words ![ ^1]\n\n[^1]: one\n\nEnd.\n"],
    ["a list-like note after indented code", "Call[^1]\n\n    code\n\n[^1]: 2) two\n"],
    ["a list-like note after a blank line", "Call[^1] text\n\n[^1]: 2019. Smith et al.\n"],
    ["CRLF", "x[^1]\r\n\r\n[^1]: one\r\n\r\n    more\r\n\r\n# Heading\r\n"],
    ["a lone CR", "x[^1]\n\n[^1]: one\r# Heading\n\nEnd.\n"],
  ])("equals a whole render with %s", async (_, text) => {
    const padding = perf100.slice(0, 40_000);
    expect(padding).not.toContain("<!--"); // This fixture must parse as both MD and MDX.
    const document = `${text}\n${padding}`;
    for (const limits of [finest, coarse, undefined])
      for (const kind of ["md", "mdx"] as const)
        await expectEquivalent(new SegmentedRenderer(kind, limits), kind, document, "edge");
  });

  it("keeps an escaped NUL in an MDX attribute from standing for a line or a number", async () => {
    const text = '# H\n\n$x$ y[^1]\n\n<a title={"\\0L1\\0 \\0N0\\0"}>x</a>\n\n[^1]: note\n',
      html = await new SegmentedRenderer("mdx", finest).render(text);
    expect(html).toBe(await whole("mdx", text));
    expect(html).toContain('title="\uFFFDL1\uFFFD \uFFFDN0\uFFFD"');
  });

  it.each([
    ["an open fence in a list", "- ```\n  open\n\n> q\n"],
    ["an open formula in a list", "- $$\n  x\n - $$\n\n> q\n"],
    ["indented code", "    code\n\n> -\n"],
    ["an open fence after a byte order mark", "\uFEFF- ~~~\n\n\n> q\n"],
  ])("ends %s before a quote like a whole render", async (_, text) => {
    await expectEquivalent(new SegmentedRenderer("md", finest), "md", text, "quote");
  });

  it.each([
    ["a bold name", "**Speaker:**"],
    ["a list", "- item\n  more"],
  ])("renders one segment after an edit in quotes after %s", async (_, line) => {
    const text = `${line}\n\n> ${"words ".repeat(30)}\n\n`.repeat(300),
      middle = text.indexOf("words", text.length / 2),
      renderer = new SegmentedRenderer("md");
    await renderer.render(text);
    expect(renderer.assembledSegmentCount).toBeGreaterThan(2);
    await expectEquivalent(renderer, "md", `${text.slice(0, middle)}new ${text.slice(middle)}`, "edit");
    expect(renderer.renderedSegmentCount).toBeLessThanOrEqual(2);
  });

  it("leaves no half of a CRLF in the message of a formula with an error", async () => {
    // The message quotes 15 characters after the error, here up to the CR of a CRLF.
    const text = "$$\r\nz\r\n$$x\r\n\r\nPlain.\r\n\r\nmore\r\n",
      html = await new SegmentedRenderer("md", finest).render(text);
    expect(html).toContain("KaTeX parse error");
    expect(html).toContain("\n\nPlain.\n\n…");
    expect(html).not.toMatch(/\r(?!\n)/u);
  });

  // Keep all 600 edits, but give each independent group its own normal Vitest deadline.
  it.each([1, 11, 21, 31, 41, 51])("patches the page like a fresh render from seed %i", async (first) => {
    registerHighlightLanguages();
    let patched = 0;
    for (let seed = first; seed < first + 10; seed += 1) {
      const renderer = new SegmentedRenderer("md", finest),
        root = document.createElement("main");
      let shown: Awaited<ReturnType<SegmentedRenderer["renderPreview"]>>["segments"];
      for (const text of edits("md", seed * 101, 10)) {
        const slots = new PreviewMathSlots(),
          next = await renderer.renderPreview(text, slots);
        const parse = (html: string): HTMLElement => {
          const parsed = document.createElement("main");
          parsed.innerHTML = html;
          return parsed;
        };
        const result =
          shown && next.segments
            ? patchMarkdownSegments(root, shown, next.segments, parse, undefined, slots)
            : undefined;
        if (result?.patched) patched += 1;
        else {
          root.innerHTML = next.html;
          hydrateMathSlots(root, slots);
          highlightCodeBlocks(root);
        }
        shown = next.segments;
        const fresh = parse(await whole("md", text));
        highlightCodeBlocks(fresh);
        expect(root.innerHTML, JSON.stringify(text)).toBe(fresh.innerHTML);
      }
    }
    expect(patched).toBeGreaterThan(25);
  });
});
