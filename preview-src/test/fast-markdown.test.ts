import { describe, expect, it } from "vitest";
import type { PreviewFileKind } from "../src/bridge";
import { tryFastMarkdownSegment } from "../src/fast-markdown";
import type { PreviewLineBreaks } from "../src/line-breaks";
import { renderSegment } from "../src/pipeline";
import { randomMarkdown } from "./random-markdown";
import type { RenderedSegment } from "../src/segment-assembly";

declare const process: { env: { FAST_MARKDOWN_INPUTS?: string; FAST_MARKDOWN_SEED?: string } };

// For a long run: FAST_MARKDOWN_INPUTS=200000 FAST_MARKDOWN_SEED=7 npx vitest run test/fast-markdown.test.ts
const inputCount = Number(process.env.FAST_MARKDOWN_INPUTS ?? 4_000);
const seed = Number(process.env.FAST_MARKDOWN_SEED ?? 1);

/** The remark pipeline alone. `renderSegment` never takes the fast path. */
function fullRender(
  text: string,
  lineBreaks: PreviewLineBreaks,
  fileKind: PreviewFileKind,
): RenderedSegment | string {
  // A segment cut after a blank line is followed by the next segment's first line.
  const nextLine = text.endsWith("\n\n") ? text.split("\n").length : undefined;
  try {
    return renderSegment(fileKind, text, nextLine, lineBreaks);
  } catch (error) {
    return (error as Error).message;
  }
}

/** Whether the fast path took `text`; fails when it renders something else than remark. */
function takesFastPath(
  text: string,
  lineBreaks: PreviewLineBreaks = "standard",
  fileKind: PreviewFileKind = "md",
): boolean {
  const fast = tryFastMarkdownSegment(text, lineBreaks, undefined, fileKind);
  if (fast)
    expect(fast, `${fileKind} ${lineBreaks} ${JSON.stringify(text)}`).toEqual(
      fullRender(text, lineBreaks, fileKind),
    );
  return fast !== undefined;
}

describe("fast Markdown path", () => {
  it.each([
    // Loose lists
    "- First point.\n\n- Second point.\n\n- Third point.", "- [ ] a\n\n- [x] b\n", "- a\n\n- b\n", "- a\n \n- b\n", "- a\n\n- b\n\n- c\n\nend\n",
    "- a\n\n  more\n", "- a\n\n1. b\n", "- a\n\n* b\n",
    // Tables whose delimiter row starts with a colon
    "名稱 | 值\n:--- | ---:\na | 1", "a | b\n:--- | ---:\n1 | 2\n", "a\n:-:\nb\n", "> a | b\n> :-- | --\n", "> a | b\n> :-- | --\n> x | y\n",
    // Emphasis next to punctuation or a wide space, and runs of three
    "這是**「重點」**的說明。", "他說**注意！**然後離開。", 'a*"foo"*b', "foo**(bar)**baz", "PASS。**Fixture缺陷修正。**另三個", "他**重點：**說明",
    "中**\u3000**", "*:\u3000*", "a*\u00a0b*", "x *a**b*", "x **a***",
    // Lists, headings and quotes
    "- 1. foo", "- 1.", "- 1)\tfoo", "1.", "a\n1.", "- [ ] ", "- [ ]  \t", "- a ", "- a\t\n- b", "##  ", "## \t", "> Title\n> ===",
    // Fences and math blocks that a longer or an indented fence closes
    "```\na\n````\nb\n```", "```\na\n   ```\nb\n```", "$$\na\n$$$\nb\n$$", "$$\na\n  $$\nb\n$$", "```\u3000js\na\n```", "```\n\u0000\n```", "```math\nx\n```",
    // Tables
    "|\n| - |", "|a|\u3000\n|-|", "|a|\n|-|\u3000", "|\u3000a\u3000|\u00a0b|\n|-|-|",
    // Code spans, math and URLs
    "`c``c`", "$a$$b$", "[a](https://e.com/?a&copy)", "![a](https://e.com/?a&copy)", "[a](?a&copy;)", "[a](b[0])", "[a](it's)", "![it's](a)", "a\n[ ](b)", "> a\n> $\t$",
  ])("matches remark for %j", (text) => {
    takesFastPath(text);
    takesFastPath(text, "preserve");
    takesFastPath(text, "standard", "mdx");
  });

  it.each([
    "# 標題 one\n\n他說**注意**！ a**b**c *d* `e` $f$\nnext line\n", "- a\n- [x] b\n\nend\n", "> a\n> b\n", "| a | b |\n|:-|--:|\n| `1` | $2$ |\n",
    "```js\nlet a\n````\n\n$$\nx\n$$$\n", "[a](https://e.com/?a=1&b=2) ![b](images/b.png)",
  ])("takes the fast path for %j", (text) => {
    expect(takesFastPath(text)).toBe(true);
    expect(takesFastPath(text, "preserve")).toBe(true);
    expect(takesFastPath(text, "standard", "mdx")).toBe(true);
  });

  it.each([
    "a {b} c", "{a}", "# {a}", "- {a}", "| {a} |\n| - |", "**{a}**", "[{a}](b)", "> {a}", "a\n{b}", "import a from 'a'", "export const a = 1",
    "importa a", "a\nimport b from 'b'", "- import a", "a }", "`{a}` b", "$x^{2}$ b", "```js\n<A>{a}</A>\n```", "$$\n{a}\n$$", "| `{a}` |\n| - |",
    "[a](mailto:b@c.d)", "[a](tel:1)", "![a](ftp://b/c)", "[a](HTTP://b)", "![a](data:b)", "[a](b:c)", "[a](./b:c)", "[a](?b:c)", "![a](//b/c)",
  ])("matches remark in MDX for %j", (text) => {
    takesFastPath(text, "standard", "mdx");
    takesFastPath(`Before.\n\n${text}\n\nAfter.\n`, "preserve", "mdx");
  });

  it.each(["`{a}` b", "$x^{2}$ b", "```js\n<A>{a}</A>\n```", "a }", "- import a", "[a](https://b.c)"])(
    "takes the fast path in MDX for %j",
    (text) => expect(takesFastPath(text, "standard", "mdx")).toBe(true),
  );

  it("matches remark for random documents", { timeout: 600_000 }, () => {
    const next = randomMarkdown(seed);
    let taken = 0;
    for (let index = 0; index < inputCount; index += 1) {
      const text = next();
      if (takesFastPath(text, index % 2 === 0 ? "standard" : "preserve")) taken += 1;
      takesFastPath(text, index % 2 === 0 ? "standard" : "preserve", "mdx");
    }
    expect(taken).toBeGreaterThan(inputCount / 10);
  });
});

describe("long runs of blanks", () => {
  // `/[ \t]+$/` tries every start inside a run, which took over a second for 30,000 blanks.
  const blanks = " ".repeat(30_000);
  it.each([
    ["a list item", `- a${blanks}b\n`],
    ["a table cell", `| a |\n| --- |\n| a${blanks}b |\n`],
    ["a heading", `# a${blanks}b\n`],
  ])("reads %s in linear time", (_name, text) => {
    const start = performance.now();
    expect(takesFastPath(text)).toBe(true);
    expect(performance.now() - start).toBeLessThan(500);
  });
});
