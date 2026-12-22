import { describe, expect, it, vi } from "vitest";
import {
  applied,
  block,
  caret,
  caretPlace,
  compose,
  edits,
  input,
  messages,
  press,
  render,
  type,
  usePreviewPage,
} from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.4–§2.6: the editing session where the page and
// the source can part: pending whitespace, compositions, islands, formatting boundaries,
// and renders that replace what the session holds.

usePreviewPage();

describe("preview text edit session at its edges", () => {
  it("finds the block it begins in the source as it is after the page's edits", async () => {
    // The page's line numbers are the last render's until the render of an edit arrives.
    await render(1, "a\nb\nc\n\nsame\n\nsame\n");
    const [first, second, third] = Array.from(document.querySelectorAll<HTMLElement>("#preview-root p"));
    press(first);
    const text = first.firstChild!;
    caret(text, 4);
    expect(input(first, "deleteContentBackward", null, [text, 1, text, 4])).toBe(true);
    expect(first.textContent).toBe("ac");
    // The second paragraph's line is the third's in the edited source, and its text is too.
    press(second);
    caret(second.firstChild!, 4);
    type(second, "X");
    expect(edits().at(-1)).toMatchObject({ sequence: 2, offset: 8, length: 0, replacement: "X" });
    press(third);
    caret(third.firstChild!, 0);
    type(third, "Y");
    expect(edits().at(-1)).toMatchObject({ sequence: 3, offset: 11, length: 0, replacement: "Y" });

    // The render of the last edit gives the page the edited source's line numbers.
    await render(2, "ac\n\nsameX\n\nYsame\n", { textEdit: { renderID: 1, sequence: 3 } });
    expect(second.getAttribute("data-line")).toBe("3");
    press(second);
    caret(second.firstChild!, 0);
    type(second, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 4, offset: 4, length: 0, replacement: "Z" });
  });

  it("deletes pending whitespace, and drops it when the caret leaves it", async () => {
    await render(1, "Hello world\n");
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild!;
    caret(text, 11);
    // Deleting back to the space removes it from the source and keeps it in the page.
    expect(input(paragraph, "deleteContentBackward", null, [text, 6, text, 11])).toBe(true);
    expect(edits()).toEqual([expect.objectContaining({ offset: 5, length: 6, replacement: "" })]);
    expect(paragraph.textContent).toBe("Hello\u{a0}");
    expect(input(paragraph, "deleteContentBackward", null, [text, 5, text, 6])).toBe(true);
    expect(paragraph.textContent).toBe("Hello");
    expect(edits()).toHaveLength(1);

    // Typing elsewhere drops the space: the caret has left it.
    type(paragraph, " ");
    caret(paragraph.firstChild!, 2);
    type(paragraph, "x");
    expect(paragraph.textContent).toBe("Hexllo");
    expect(edits().at(-1)).toMatchObject({ offset: 2, length: 0, replacement: "x" });
    expect(caretPlace()).toEqual({ text: "Hexllo", offset: 3 });
  });

  it("writes no no-break space for a composition before pending whitespace", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    type(paragraph, " ");
    const text = paragraph.firstChild as Text;
    caret(text, 0);
    compose(paragraph, () => {
      text.data = `臺${text.data}`;
      caret(text, 1);
    });
    await vi.waitFor(() => expect(edits()).toEqual([expect.objectContaining({ offset: 0, length: 0, replacement: "臺" })]));
    expect(paragraph.textContent).toBe("臺Hello");
  });

  // WebKit rebalances the whitespace beside the text it composes: in the actual-Zhuyin run
  // (PT4) the space after a composition came back a no-break space, and was written over.
  it.each([
    ["at the end of bold text", "bold", "Hello **bold臺** world\n"],
    ["just after bold text", "after", "Hello **bold**臺 world\n"],
  ] as const)("writes only the composed text %s, beside a space WebKit changed", async (_, where, expected) => {
    const source = "Hello **bold** world\n";
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    const bold = paragraph.querySelector("strong")!.firstChild as Text;
    const after = paragraph.lastChild as Text;
    const [node, offset] = where === "bold" ? [bold, 4] : [after, 0];
    caret(node, offset);
    compose(paragraph, () => {
      node.insertData(offset, "臺");
      after.data = after.data.replace(" ", " ");
      caret(node, offset + 1);
    });
    await vi.waitFor(() => expect(edits()).toHaveLength(1));
    expect(edits()[0]).toMatchObject({ length: 0, replacement: "臺" });
    expect(applied(source)).toBe(expected);
    expect(paragraph.textContent).toBe("Hello bold臺 world");
    expect(paragraph.querySelector("strong")!.textContent).toBe(where === "bold" ? "bold臺" : "bold");
  });

  it("puts back a space WebKit changed for a composition that wrote nothing", async () => {
    await render(1, "Hello **bold** world\n");
    const paragraph = block("p");
    press(paragraph);
    const after = paragraph.lastChild as Text;
    caret(after, 0);
    compose(paragraph, () => {
      after.data = after.data.replace(" ", " ");
      caret(after, 0);
    });
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(edits()).toEqual([]);
    expect(paragraph.textContent).toBe("Hello bold world");
    expect(caretPlace()).toEqual({ text: " world", offset: 0 });
  });

  it("edits a heading in place, its anchor and all", async () => {
    const quoted = `${"Filler paragraph with enough words to make segments.\n\n".repeat(60)}> ## Quoted\n`;
    for (const [index, [text, selector]] of ([["# Title\n\nBody\n", "h1"], [quoted, "blockquote h2"]] as const).entries()) {
      const renderID = 1 + index * 2;
      messages.length = 0;
      await render(renderID, text);
      const heading = block(selector);
      press(heading);
      const line = heading.firstChild!;
      caret(line, line.textContent!.length);
      type(heading, "x");
      const edit = edits()[0];
      const next = text.slice(0, edit.offset) + edit.replacement + text.slice(edit.offset);
      await render(renderID + 1, next, { textEdit: { renderID, sequence: 1 } });
      expect(block(selector), selector).toBe(heading);
      expect(heading.getAttribute("contenteditable")).toBe("plaintext-only");
      expect(heading.firstChild).toBe(line);
      heading.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    }
  });

  it("refuses a change in or across an island, and puts back a composition there", async () => {
    await render(1, "See `code` end\n\n- Parent\n  - Child\n");
    const paragraph = block("p");
    press(paragraph);
    const [see, end] = [paragraph.firstChild!, paragraph.lastChild!];
    const code = paragraph.querySelector("code")!.firstChild as Text;
    caret(code, 2);
    expect(input(paragraph, "insertText", "x")).toBe(true);
    expect(input(paragraph, "deleteContentBackward", null, [see, 2, code, 2])).toBe(true);
    expect(input(paragraph, "deleteContentBackward", null, [see, 2, end, 1])).toBe(true);
    expect(paragraph.textContent).toBe("See code end");

    compose(paragraph, () => {
      code.data = "co臺de";
    });
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(paragraph.textContent).toBe("See code end");
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");

    // The nested item is a block of its own.
    const parent = block("li");
    const shown = parent.textContent;
    press(parent);
    caret(parent.querySelector("li")!.firstChild!, 5);
    expect(input(parent, "insertText", "x")).toBe(true);
    expect(parent.textContent).toBe(shown);
    expect(edits()).toEqual([]);
  });

  it("reads an ended composition before what comes next", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    const commit = (committed: string) => compose(paragraph, () => {
      const text = paragraph.firstChild as Text;
      text.data += committed;
      caret(text, text.data.length);
    });
    // Another composition, typing, the end of the session: each comes before the timer.
    commit("臺");
    paragraph.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    expect(edits().map((edit) => edit.replacement)).toEqual(["臺"]);
    paragraph.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
    commit("北");
    expect(input(paragraph, "insertText", "!")).toBe(true);
    commit("市");
    press(block("p:last-of-type") ?? document.body);
    paragraph.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    expect(edits().map((edit) => edit.replacement)).toEqual(["臺", "北", "!", "市"]);
    expect(paragraph.textContent).toBe("Hello臺北!市");
    expect(paragraph.hasAttribute("contenteditable")).toBe(false);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(edits()).toHaveLength(4);
  });

  it("drops marked text the input method has not committed when the session ends", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild as Text;
    caret(text, 5);
    paragraph.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    text.data = "Helloㄊㄞˊ";
    paragraph.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, isComposing: true }));
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    paragraph.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(paragraph.textContent).toBe("Hello");
    expect(paragraph.hasAttribute("contenteditable")).toBe(false);
    expect(edits()).toEqual([]);
  });

  it("shows the change in the text node of the run the source edit changed", async () => {
    await render(1, "He said **hello**\n\na**b**\n\nba**aa**\n");
    const [first, second, third] = Array.from(document.querySelectorAll<HTMLElement>("#preview-root p"));
    press(first);
    caret(first.firstChild!, 8);
    type(first, "hi");
    expect(edits().map((edit) => [edit.offset, edit.replacement])).toEqual([[8, "h"], [9, "i"]]);
    expect(first.innerHTML).toBe("He said hi<strong>hello</strong>");

    press(second);
    caret(second.querySelector("strong")!.firstChild!, 0);
    type(second, " ");
    expect(edits().at(-1)).toMatchObject({ replacement: " " });
    expect(second.innerHTML).toBe("a <strong>b</strong>");

    press(third);
    const text = third.firstChild!;
    expect(input(third, "deleteContentBackward", null, [text, 1, text, 2])).toBe(true);
    expect(third.innerHTML).toBe("b<strong>aa</strong>");
  });

  it("ends on a render Swift does not name, even of the same text", async () => {
    await render(1, "Hello\n");
    press(block("p"));
    // Another document with the same text, or the editor's change and its undo.
    await render(2, "Hello\n", { version: 1 });
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    type(block("p"), "!");
    expect(edits()).toEqual([expect.objectContaining({ renderID: 2, version: 1, sequence: 1 })]);
  });

  it("ends when the focus leaves from a link in the block", async () => {
    await render(1, "Go [link](https://e.com) now\n");
    const paragraph = block("p");
    press(paragraph);
    block("a").dispatchEvent(new FocusEvent("focusout", { bubbles: true, relatedTarget: paragraph }));
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    block("a").dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(paragraph.hasAttribute("contenteditable")).toBe(false);
  });

  it("does not let a render of an earlier edit replace the block", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    type(paragraph, "!?");
    // The page is ahead of it, so it is not shown, and the block is not replaced.
    await render(2, "# Hello!\n", { textEdit: { renderID: 1, sequence: 1 } });
    expect(paragraph.isConnected).toBe(true);
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    const { textEditGuard } = await import("../src/text-edit-guard");
    expect(textEditGuard.block).toBe(paragraph);
  });
  it("reads a composition at a formatting boundary as typing there would be", async () => {
    await render(1, "c**d**\n\n**b** c\n");
    const [first, second] = Array.from(document.querySelectorAll<HTMLElement>("#preview-root p"));
    press(first);
    const bold = first.querySelector("strong")!.firstChild as Text;
    caret(bold, 0);
    compose(first, () => {
      bold.data = `臺${bold.data}`;
      caret(bold, 1);
    });
    await vi.waitFor(() => expect(edits()).toHaveLength(1));
    expect(edits()[0]).toMatchObject({ offset: 3, replacement: "臺" });
    expect(first.innerHTML).toBe("c<strong>臺d</strong>");

    press(second);
    const after = second.lastChild as Text;
    caret(after, 0);
    compose(second, () => {
      after.data = `臺${after.data}`;
      caret(after, 1);
    });
    await vi.waitFor(() => expect(edits()).toHaveLength(2));
    expect(edits()[1]).toMatchObject({ replacement: "臺" });
    expect(edits()[1].offset).toBe("c**臺d**\n\n**b**".length);
    expect(second.innerHTML).toBe("<strong>b</strong>臺 c");
  });

  it("applies input that comes before the composition is read, at the range WebKit named", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild as Text;
    caret(text, 5);
    compose(paragraph, () => {
      text.data = "Hello臺";
      caret(text, 6);
    });
    expect(input(paragraph, "insertText", "!", [text, 6, text, 6])).toBe(true);
    expect(input(paragraph, "deleteContentBackward", null, [text, 6, text, 7])).toBe(true);
    expect(edits().map((edit) => [edit.offset, edit.length, edit.replacement])).toEqual([[5, 0, "臺"], [6, 0, "!"], [6, 1, ""]]);
    expect(paragraph.textContent).toBe("Hello臺");
  });

  it("keeps a heading's anchor with the text rendered", async () => {
    await render(1, "# Title\n\n## Title\n");
    const heading = block("h1");
    press(heading);
    caret(heading.firstChild!, 5);
    type(heading, "x");
    await render(2, "# Titlex\n\n## Title\n", { textEdit: { renderID: 1, sequence: 1 } });
    expect(block("h1")).toBe(heading);
    expect(heading.id).toBe("plainsong-heading-titlex");
    expect(block("h2").id).toBe("plainsong-heading-title");
  });

  it("keeps the pending whitespace before the caret, and puts back what a refused change dropped", async () => {
    await render(1, "Hello\n\nA &amp; B\n");
    const [first, second] = Array.from(document.querySelectorAll<HTMLElement>("#preview-root p"));
    press(first);
    caret(first.firstChild!, 5);
    type(first, "  ");
    expect(first.textContent).toBe("Hello\u{a0}\u{a0}");
    caret(first.firstChild!, 6);
    type(first, "x");
    expect(first.textContent).toBe("Hello x");
    expect(edits().at(-1)).toMatchObject({ offset: 5, replacement: " x" });

    // A character reference makes its text read-only.
    press(second);
    caret(second.firstChild!, 5);
    type(second, " ");
    expect(second.textContent).toBe("A & B\u{a0}");
    caret(second.firstChild!, 1);
    expect(input(second, "insertText", "x")).toBe(true);
    expect(second.textContent).toBe("A & B\u{a0}");
  });
  it("drops or puts back pending whitespace in the middle of the text without touching the rest", async () => {
    await render(1, "foo\nbar\n\nHello\n\nfoo\nbaz\n\nfoo\nbar &amp; baz\n");
    const [first, second, third, fourth] = Array.from(document.querySelectorAll<HTMLElement>("#preview-root p"));
    // A space before a soft line break is dropped by Markdown, so it is pending.
    press(first);
    caret(first.firstChild!, 3);
    type(first, " ");
    expect(first.textContent).toBe("foo\u{a0}\nbar");
    caret(first.firstChild!, 7);
    type(first, "x");
    expect(first.textContent).toBe("foo\nbaxr");
    expect(edits().at(-1)).toMatchObject({ offset: 6, length: 0, replacement: "x" });

    press(second);
    caret(second.firstChild!, 0);
    type(second, " ");
    caret(second.firstChild!, 4);
    type(second, "x");
    expect(second.textContent).toBe("Helxlo");

    press(third);
    caret(third.firstChild!, 3);
    type(third, "  ");
    caret(third.firstChild!, 4);
    type(third, "x");
    expect(third.textContent).toBe("foo x\nbaz");
    expect(edits().at(-1)).toMatchObject({ length: 0, replacement: " x" });

    // A character reference makes its text read-only.
    press(fourth);
    caret(fourth.firstChild!, 3);
    type(fourth, " ");
    caret(fourth.firstChild!, 10);
    expect(input(fourth, "insertText", "x")).toBe(true);
    expect(fourth.textContent).toBe("foo\u{a0}\nbar & baz");
  });
});

// A composition is read a moment after it ended. A render the page's edits did not make, or
// one that cannot be shown, ends the session first, and the input is sent all the same:
// Swift's version check decides whether it still applies.
describe("a composition that has just ended when the session has to end", () => {
  /** Composes `臺` at the end of the first paragraph, and does not wait for it to be read. */
  function composeAtEnd(): void {
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild as Text;
    caret(text, text.length);
    compose(paragraph, () => {
      text.appendData("臺");
      caret(text, text.length);
    });
    expect(edits()).toEqual([]);
  }

  const sent = { renderID: 1, version: 1, sequence: 1, offset: 5, length: 0, replacement: "臺" };

  it("is sent before a render of the same version, as a changed setting makes", async () => {
    await render(1, "Hello\n");
    composeAtEnd();
    await render(2, "Hello\n", { version: 1, theme: "dark" });
    expect(edits()).toEqual([expect.objectContaining(sent)]);
    // Swift applies it, and its render shows it.
    await render(3, "Hello臺\n", { textEdit: { renderID: 1, sequence: 1 } });
    expect(block("p").textContent).toBe("Hello臺");
  });

  it("is sent before a render that cannot be shown ends the chain", async () => {
    await render(1, "Hello\n", { fileKind: "mdx" });
    composeAtEnd();
    await render(2, "Hello\n\n<Broken\n", { fileKind: "mdx" });
    expect(edits()).toEqual([expect.objectContaining(sent)]);
  });

  it("is sent once, and leaves another version's text as rendered", async () => {
    await render(1, "Hello\n");
    composeAtEnd();
    await render(2, "Changed\n");
    await new Promise((resolve) => setTimeout(resolve, 5));
    expect(edits()).toEqual([expect.objectContaining(sent)]);
    expect(block("p").textContent).toBe("Changed");
    expect(document.querySelector("[contenteditable]")).toBeNull();
  });
});
