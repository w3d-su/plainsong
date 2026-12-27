import { describe, expect, it } from "vitest";
import { renderMarkdown } from "../src/pipeline";
import { domOwnText } from "../src/text-edit-dom";
import {
  applied, block, caret, edits, editing, input, key, pageOnly, press, render, type, usePreviewPage,
} from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.10: Return in a heading whose next line has text.
// The heading's line keeps that text out of it, and the new paragraph's does not. The page
// must show what a render of its source shows, and the source around the heading must stay
// as it was, or a later deletion takes text with it that is not in the paragraph.

usePreviewPage();

/** What the blocks of a page show, in order, without what is in the page only. */
function shown(root: Element): string[] {
  return Array.from(root.querySelectorAll("h1, h2, h3, h4, h5, h6, p, li, pre, hr, blockquote"))
    .filter((element) => !element.matches(pageOnly)).map((element) => `${element.tagName}:${domOwnText(element).trim()}`);
}

interface Case {
  /** The source before the heading's marker, the marker, and the source after its text. */
  above: string;
  mark: string;
  below: string;
  /** What a line has before its text in what the heading is in. */
  prefix?: string;
  /** Whether a blank line keeps `below` out of the paragraph. */
  apart: boolean;
}

const cases: Record<string, Case> = {
  "a paragraph": { above: "", mark: "# ", below: "\nNext para\n", apart: true },
  "a paragraph, and one above it": { above: "Intro\n", mark: "### ", below: "\nNext para\n", apart: true },
  "a setext heading": { above: "", mark: "# ", below: "\nNext\n====\n", apart: true },
  "a line of dashes": { above: "", mark: "# ", below: "\n---\n\nEnd\n", apart: true },
  "an item numbered 2": { above: "- a\n", mark: "## ", below: "\n2. two\n3. three\n", apart: true },
  "a list": { above: "", mark: "# ", below: "\n- one\n- two\n", apart: true },
  "indented code": { above: "", mark: "# ", below: "\n    code\n", apart: true },
  "a paragraph in its block quote": { above: "> ", mark: "# ", below: "\n> Next para\n", prefix: "> ", apart: true },
  "a paragraph after its block quote": { above: "> ", mark: "# ", below: "\nNext para\n", prefix: "> ", apart: true },
  "nothing at the end of the file": { above: "Intro\n\n", mark: "# ", below: "", apart: false },
  "a blank line": { above: "Intro\n\n", mark: "# ", below: "\n\nNext para\n", apart: false },
};

/** Edits a heading `Title`, and checks the source and the page after each step. */
async function start({ above, mark, below, prefix = "", apart }: Case, eol: string, rendered: boolean) {
  const lines = (text: string) => text.replaceAll("\n", eol);
  const head = lines(above + mark);
  const tail = lines(below);
  const source = `${head}Title${tail}`;
  const blank = lines(`\n${prefix.trimEnd()}`);
  const gap = `${blank}${lines("\n")}${prefix}`;
  let renderID = 1;
  await render(renderID, source);
  const heading = () => block(`h${mark.length - 1}`);
  press(heading());
  return {
    heading,
    /** `middle` is all the source has between what is before the heading's text and what is
     * after it. `|` is where the paragraph starts. */
    async expects(middle: string) {
      const text = applied(source);
      const expected = middle.replaceAll("|", gap) + (apart ? blank : "");
      expect(text).toBe(head + expected + tail);
      const root = document.createElement("main");
      root.innerHTML = await renderMarkdown(text);
      expect(shown(document.querySelector("#preview-root")!)).toEqual(shown(root));
      if (rendered) await render(++renderID, text, { textEdit: { renderID: 1, sequence: edits().length } });
    },
  };
}

/** Deletes characters of the paragraph, at the range WebKit names. */
function remove(inputType: string, from: number, to: number) {
  const text = editing().firstChild!;
  caret(text, inputType === "deleteContentForward" ? from : to);
  input(editing(), inputType, null, [text, from, text, to]);
}

describe("Return in a heading, with text or nothing on the next line", () => {
  it("keeps the paragraph on the next line when the new paragraph is deleted", async () => {
    const source = "# Title\nNext para\n";
    await render(1, source);
    press(block("h1"));
    caret(block("h1").firstChild!, 2);
    key(block("h1"), "Enter");
    remove("deleteContentBackward", 0, 3);
    expect(applied(source)).toMatch(/^# Ti\n+Next para\n$/);
  });

  const runs = Object.keys(cases).flatMap((name) => [["\n", false], ["\r\n", true]].map(([eol, rendered]) =>
    ({ name, eol: eol as string, rendered: rendered as boolean })));

  it.each(runs)("changes only the heading and the new paragraph above $name ($eol, rendered: $rendered)", async ({ name, eol, rendered }) => {
    const { heading, expects } = await start(cases[name], eol, rendered);
    caret(heading().firstChild!, 2);
    key(heading(), "Enter");
    await expects("Ti|tle");

    // Both ends of the paragraph.
    caret(editing().firstChild!, 3);
    type(editing(), "s");
    await expects("Ti|tles");
    remove("deleteContentBackward", 3, 4);
    await expects("Ti|tle");
    remove("deleteContentForward", 0, 1);
    await expects("Ti|le");
    const sent = edits().length;
    const next = editing().nextElementSibling;
    caret(editing().firstChild!, 2);
    input(editing(), "deleteContentForward", null, [editing().firstChild!, 2, next ?? editing().firstChild!, next ? 0 : 2]);
    expect(edits()).toHaveLength(sent);

    // The whole of it, and its next text.
    remove("deleteContentBackward", 0, 2);
    await expects("Ti");
    type(editing(), "x");
    await expects("Ti|x");

    // Backspace at its start joins it to the heading, which Return splits again.
    caret(editing().firstChild!, 0);
    key(editing(), "Backspace");
    await expects("Tix");
    expect(editing()).toBe(heading());
    caret(heading().firstChild!, 2);
    key(heading(), "Enter");
    await expects("Ti|x");
  });

  it.each(runs)("starts a paragraph after the heading, above $name ($eol, rendered: $rendered)", async ({ name, eol, rendered }) => {
    const { heading, expects } = await start(cases[name], eol, rendered);
    caret(heading().firstChild!, 5);
    key(heading(), "Enter");
    expect(edits()).toEqual([]);
    type(editing(), "x");
    await expects("Title|x");
    // The heading is still found on its line before the render has come.
    press(heading());
    expect(editing()).toBe(heading());
    caret(heading().firstChild!, 5);
    type(heading(), "s");
    await expects("Titles|x");
  });
});

describe("leaving a list with text on the next line", () => {
  it("keeps the line of dashes under the list out of the new paragraph", async () => {
    const source = "- one\n---\n";
    await render(1, source);
    press(block("li"));
    caret(block("li").firstChild!, 3);
    key(block("li"), "Enter");
    key(editing(), "Enter");
    type(editing(), "x");
    expect(applied(source)).toBe("- one\n\nx\n\n---\n");
  });
});
