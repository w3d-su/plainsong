import { describe, expect, it } from "vitest";
import kitchenSink from "../../Fixtures/kitchen-sink.md?raw";
import kitchenSinkMdx from "../../Fixtures/kitchen-sink.mdx?raw";
import { previewLineBreaks } from "../src/line-breaks";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import { SegmentedRenderer } from "../src/segmented-render";
import { expectEquivalent, finest } from "./segmented-render-helpers";

const preserve = (text: string) => renderMarkdown(text, "preserve");

function element(html: string, selector: string): HTMLElement {
  const container = document.createElement("div");
  container.innerHTML = html;
  return container.querySelector<HTMLElement>(selector)!;
}

describe("preserved single line breaks", () => {
  it("leaves the standard render unchanged", async () => {
    const html = await renderMarkdown("one\ntwo\n");
    expect(html).toBe('<p data-line="1">one\ntwo</p>');
    expect(html).not.toContain("<br>");
  });

  it("breaks a paragraph at each single line ending", async () => {
    expect(await preserve("one\ntwo\nthree\n")).toBe('<p data-line="1">one<br>\ntwo<br>\nthree</p>');
  });

  it("treats CRLF and CR as one line ending", async () => {
    expect(await preserve("one\r\ntwo\rthree\n")).toBe('<p data-line="1">one<br>\ntwo<br>\nthree</p>');
  });

  it("adds no second break after a hard break", async () => {
    const html = await preserve("spaces  \nbackslash\\\nsoft\nend\n");
    expect(html.match(/<br>/g)).toHaveLength(3);
    expect(html).toContain("soft<br>\nend");
  });

  it("does not add a break where a blank line ends the paragraph", async () => {
    expect(await preserve("one\n\ntwo\n")).toBe('<p data-line="1">one</p>\n<p data-line="3">two</p>');
  });

  it("breaks inside list items, block quotes, emphasis, links and setext headings", async () => {
    expect(element(await preserve("- one\n  two\n"), "li").innerHTML).toBe("one<br>\ntwo");
    expect(element(await preserve("> one\n> two\n"), "p").innerHTML).toBe("one<br>\ntwo");
    expect(element(await preserve("*one\ntwo*\n"), "em").innerHTML).toBe("one<br>\ntwo");
    expect(element(await preserve("[one\ntwo](https://example.com)\n"), "a").innerHTML).toBe("one<br>\ntwo");
    expect(element(await preserve("One\nTwo\n===\n"), "h1").innerHTML).toBe("One<br>\nTwo");
  });

  it("keeps a multi-line setext heading's ID", async () => {
    const id = (html: string) => element(html, "h1").id;
    expect(id(await preserve("One\nTwo\n===\n"))).toBe(id(await renderMarkdown("One\nTwo\n===\n")));
  });

  it("leaves code, inline code, math, raw HTML and frontmatter alone", async () => {
    const text = [
      "---", "title: one", "summary: two", "---", "",
      "```js", "const a = 1;", "const b = 2;", "```", "",
      "`inline\ncode` text", "",
      "$$", "a +", "b", "$$", "",
      "$x\ny$ after", "",
      "<div>", "raw", "html", "</div>", "",
    ].join("\n");
    const html = await preserve(text);
    const standard = await renderMarkdown(text);
    expect(html).toBe(standard);
    expect(html).not.toContain("<br>");
  });

  it("breaks a paragraph's text around inline HTML, which Markdown preview drops", async () => {
    expect(element(await preserve("one <b>two</b>\nthree\n"), "p").innerHTML).toBe("one two<br>\nthree");
  });

  it("breaks MDX text and JSX children but not expressions or ESM", async () => {
    const html = await renderMdx(
      'import A from "./a"\n\none\ntwo {1 +\n2}\n\n<Note>\nthree\nfour\n</Note>\n',
      "preserve",
    );
    expect(element(html, "p").innerHTML).toContain("one<br>\ntwo");
    expect(html).toContain("three<br>\nfour");
    expect(html.match(/<br>/g)).toHaveLength(2);
  });

  it("leaves the text of MDX pre and code elements alone", async () => {
    for (const text of [
      "<pre>line 1\nline 2</pre>\n",
      "<pre>\nline 1\nline 2\n</pre>\n",
      "<pre><code>a\nb</code></pre>\n",
      "text <code>a\nb</code> after\n",
    ]) {
      const html = await renderMdx(text, "preserve");
      expect(html, text).toBe(await renderMdx(text));
      expect(html, text).not.toContain("<br>");
    }
    expect(await renderMdx("one\n<code>a\nb</code>\n", "preserve")).toContain("one<br>\n<code>a\nb</code>");
  });

  it.each([
    ["kitchen-sink.md", "md", kitchenSink],
    ["kitchen-sink.mdx", "mdx", kitchenSinkMdx],
  ] as const)("segments %s exactly like the whole render", async (name, kind, text) => {
    const renderer = new SegmentedRenderer(kind, finest, "preserve");
    await expectEquivalent(renderer, kind, text, `${name} preserve`);
    expect(await renderer.render(text)).toContain("<br>");
  });

  it("reads anything but preserve as the standard behavior", () => {
    expect(previewLineBreaks("preserve")).toBe("preserve");
    expect(previewLineBreaks("standard")).toBe("standard");
    expect(previewLineBreaks(undefined)).toBe("standard");
    expect(previewLineBreaks("Preserve")).toBe("standard");
  });
});
