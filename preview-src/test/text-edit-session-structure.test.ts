import { describe, expect, it } from "vitest";
import {
  applied, block, caret, caretPlace, compose, editing, edits, input, key, pageOnly, press, render, texts, type, usePreviewPage,
} from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.10 (gate PT13): Return, Shift-Return and Backspace
// in the page. The planners are text-edit-structure.test.ts's; these tests check what the
// page shows and sends, and that each structure edit is an undo step of its own.

usePreviewPage();

describe("preview text edit structure keys", () => {
  it("splits a paragraph with Return as one undo step, and typing after it is typing", async () => {
    const source = "Helloworld\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    expect(key(block("p"), "Enter")).toBe(true);
    expect(applied(source)).toBe("Hello\n\nworld\n");
    expect(edits().map((edit) => edit.undoStep)).toEqual(["own"]);
    expect(texts("p")).toEqual(["Hello", "world"]);
    const second = document.querySelectorAll<HTMLElement>("#preview-root p")[1];
    expect(editing()).toBe(second);
    expect(caretPlace()).toEqual({ text: "world", offset: 0 });

    // The render of the split gives the new paragraph its line and leaves it editable.
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(editing()).toBe(second);
    expect(second.getAttribute("data-line")).toBe("3");
    type(second, "!");
    expect(applied(source)).toBe("Hello\n\n!world\n");
    expect(edits()[1]).not.toHaveProperty("undoStep");
  });

  it("splits a heading into a heading and a paragraph", async () => {
    const source = "# Title\n";
    await render(1, source);
    press(block("h1"));
    caret(block("h1").firstChild!, 2);
    key(block("h1"), "Enter");
    expect(applied(source)).toBe("# Ti\n\ntle\n");
    expect(texts("h1")).toEqual(["Ti"]);
    expect(editing().tagName).toBe("P");
    expect(editing().textContent).toBe("tle");
  });

  it.each([
    ["- one\n- two\n", "li", "- on\n- e\n- two\n"],
    ["- one\n\n- two\n", "li p", "- on\n\n- e\n\n- two\n"],
    ["1. one\n2. two\n", "li", "1. on\n2. e\n3. two\n"],
  ])("splits a list item: %j", async (source, selector, expected) => {
    await render(1, source);
    press(block(selector));
    caret(block(selector).firstChild!, 2);
    key(block(selector), "Enter");
    expect(applied(source)).toBe(expected);
    expect(texts("li")).toEqual(["on", "e", "two"]);
    expect(editing().textContent).toBe("e");
    expect(editing().matches(selector)).toBe(true);
    await render(2, expected, { textEdit: { renderID: 1, sequence: 1 } });
    expect(texts("li")).toEqual(["on", "e", "two"]);
    expect(editing().textContent).toBe("e");
  });

  it("makes an unchecked task item that is toggled only once a render gives it its line", async () => {
    const source = "- [x] done\n";
    await render(1, source);
    press(block("li"));
    const text = Array.from(block("li").childNodes).find((node) => node.nodeType === 3 && node.textContent!.includes("done"))!;
    caret(text, text.textContent!.indexOf("done") + 2);
    key(block("li"), "Enter");
    expect(applied(source)).toBe("- [x] do\n- [ ] ne\n");
    const boxes = document.querySelectorAll<HTMLInputElement>("#preview-root input");
    expect(Array.from(boxes, (box) => [box.checked, box.disabled])).toEqual([[true, false], [false, true]]);
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(document.querySelectorAll<HTMLInputElement>("#preview-root input")[1].disabled).toBe(false);
  });

  it("starts an empty paragraph with Return at the end, written by its first text", async () => {
    const source = "Hello\n\nNext\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    expect(key(block("p"), "Enter")).toBe(true);
    expect(edits()).toEqual([]);
    const empty = editing();
    expect(empty.matches(`p${pageOnly}`)).toBe(true);
    expect(empty.previousElementSibling?.textContent).toBe("Hello");
    type(empty, "x");
    type(empty, "y");
    expect(applied(source)).toBe("Hello\n\nxy\n\nNext\n");
    expect(edits().map((edit) => edit.undoStep)).toEqual(["first", undefined]);
    expect(texts("p")).toEqual(["Hello", "xy", "Next"]);
    expect(document.querySelector(pageOnly)).toBeNull();
  });

  it("takes an empty block that is in the page only away when the session ends", async () => {
    await render(1, "Hello\n");
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    expect(document.querySelectorAll("#preview-root p")).toHaveLength(2);
    key(editing(), "Escape");
    expect(texts("p")).toEqual(["Hello"]);
    expect(document.querySelector(pageOnly)).toBeNull();
    expect(edits()).toEqual([]);
  });

  it("leaves a list with Return in an empty last item", async () => {
    const source = "- one\n";
    await render(1, source);
    press(block("li"));
    caret(block("li").firstChild!, 3);
    key(block("li"), "Enter");
    expect(editing().matches(`li${pageOnly}`)).toBe(true);
    key(editing(), "Enter");
    expect(texts("li")).toEqual(["one"]);
    expect(editing().matches(`ul + p${pageOnly}`)).toBe(true);
    type(editing(), "x");
    expect(applied(source)).toBe("- one\n\nx\n");
  });

  it("shows an empty block before the block with Return at its start, which a press goes into", async () => {
    const source = "Hello\n";
    await render(1, source);
    const paragraph = block("p");
    const nodes = Array.from(paragraph.parentNode!.childNodes);
    press(paragraph);
    caret(paragraph.firstChild!, 0);
    key(paragraph, "Enter");
    expect(edits()).toEqual([]);
    expect(editing()).toBe(paragraph);
    const ghost = paragraph.previousElementSibling as HTMLElement;
    expect(ghost.matches(`p${pageOnly}`)).toBe(true);
    // Backspace at the start takes it away again, with the line ending it came with.
    key(paragraph, "Backspace");
    expect(Array.from(paragraph.parentNode!.childNodes)).toEqual(nodes);

    key(paragraph, "Enter");
    press(paragraph.previousElementSibling!);
    expect(editing()).toBe(paragraph.previousElementSibling);
    type(editing(), "x");
    expect(applied(source)).toBe("x\n\nHello\n");
    expect(edits()[0].undoStep).toBe("first");
  });

  it("breaks a line with Shift-Return, and at the end of the text with the text typed after it", async () => {
    const source = "Hello world\n";
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 6);
    expect(key(paragraph, "Enter", { shiftKey: true })).toBe(true);
    expect(applied(source)).toBe("Hello\\\nworld\n");
    expect(edits()[0].undoStep).toBe("own");
    expect(paragraph.querySelector("br")).not.toBeNull();
    expect(paragraph.textContent).toBe("Hello\nworld");
    expect(caretPlace().offset).toBe(1);

    const last = paragraph.lastChild!;
    caret(last, last.textContent!.length);
    key(paragraph, "Enter", { shiftKey: true });
    expect(edits()).toHaveLength(1);
    expect(paragraph.querySelectorAll(`br${pageOnly}`)).toHaveLength(2);
    type(paragraph, "x");
    expect(applied(source)).toBe("Hello\\\nworld\\\nx\n");
    expect(edits()[1].undoStep).toBe("first");
    expect(paragraph.querySelectorAll(pageOnly)).toHaveLength(0);
    expect(paragraph.textContent).toBe("Hello\nworld\nx");
  });

  it("drops a break that waits for text with Backspace", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    key(paragraph, "Enter", { shiftKey: true });
    expect(key(paragraph, "Backspace")).toBe(true);
    expect(paragraph.querySelectorAll("br")).toHaveLength(0);
    type(paragraph, "!");
    expect(applied("Hello\n")).toBe("Hello!\n");
  });

  it("joins a paragraph to the block before with Backspace at its start", async () => {
    const source = "# One\n\nTwo\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 0);
    expect(key(block("p"), "Backspace")).toBe(true);
    expect(applied(source)).toBe("# OneTwo\n");
    expect(edits()[0].undoStep).toBe("own");
    expect(document.querySelector("#preview-root p")).toBeNull();
    expect(editing().tagName).toBe("H1");
    expect(editing().textContent).toBe("OneTwo");
    type(editing(), "-");
    expect(applied(source)).toBe("# One-Two\n");
  });

  it("refuses Backspace at the start of a heading or item, and leaves Backspace in the text to the input", async () => {
    await render(1, "Intro\n\n# Head\n\n- item\n");
    for (const selector of ["h1", "li"]) {
      press(block(selector));
      caret(block(selector).firstChild!, 0);
      expect(key(block(selector), "Backspace"), selector).toBe(true);
    }
    caret(block("li").firstChild!, 2);
    expect(key(block("li"), "Backspace")).toBe(false);
    expect(edits()).toEqual([]);
    expect(texts("h1, li, p")).toEqual(["Intro", "Head", "item"]);
  });

  it("keeps a paragraph whose last character was deleted, and writes it again with its next text", async () => {
    const source = "One\n\nX\n\nThree\n";
    await render(1, source);
    const paragraph = document.querySelectorAll<HTMLElement>("#preview-root p")[1];
    press(paragraph);
    const text = paragraph.firstChild!;
    caret(text, 1);
    expect(input(paragraph, "deleteContentBackward", null, [text, 0, text, 1])).toBe(true);
    expect(applied(source)).toBe("One\n\nThree\n");
    expect(edits()[0].undoStep).toBe("own");
    expect(editing()).toBe(paragraph);
    expect(paragraph.matches(pageOnly)).toBe(true);
    type(paragraph, "Y");
    expect(applied(source)).toBe("One\n\nY\n\nThree\n");
    expect(edits()[1].undoStep).toBe("first");
  });

  it("removes an empty block with Backspace, and the caret goes to the end of the block before", async () => {
    const source = "One\n\nX\n";
    await render(1, source);
    const paragraph = document.querySelectorAll<HTMLElement>("#preview-root p")[1];
    press(paragraph);
    caret(paragraph.firstChild!, 1);
    input(paragraph, "deleteContentBackward", null, [paragraph.firstChild!, 0, paragraph.firstChild!, 1]);
    key(paragraph, "Backspace");
    expect(edits()).toHaveLength(1);
    expect(texts("p")).toEqual(["One"]);
    expect(editing()).toBe(block("p"));
    expect(caretPlace()).toEqual({ text: "One", offset: 3 });
  });

  it("leaves a heading's marker when its text goes, and drops it with Backspace", async () => {
    const source = "Intro\n\n## H\n";
    await render(1, source);
    press(block("h2"));
    caret(block("h2").firstChild!, 1);
    input(block("h2"), "deleteContentBackward", null, [block("h2").firstChild!, 0, block("h2").firstChild!, 1]);
    expect(applied(source)).toBe("Intro\n\n## \n");
    expect(editing()).toBe(block("h2"));
    expect(block("h2").matches(pageOnly)).toBe(false);
    key(block("h2"), "Backspace");
    expect(applied(source)).toBe("Intro\n");
    expect(edits().map((edit) => edit.undoStep)).toEqual(["own", "own"]);
    expect(editing()).toBe(block("p"));
  });

  it.each([
    ["A\n\nB\n", "p", "p", ["Ax", "", "B"], "Ax\n\ny\n\nB\n"],
    ["Top\n\n- A\n- B\n\nEnd\n", "li", "li", ["Ax", "", "B"], "Top\n\n- Ax\n- y\n- B\n\nEnd\n"],
  ])("keeps an empty block in the page through the render of an earlier edit: %j", async (source, selector, shown, during, expected) => {
    await render(1, source);
    press(block(selector));
    caret(block(selector).firstChild!, 1);
    type(block(selector), "x");
    key(block(selector), "Enter");
    const empty = editing();
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(editing()).toBe(empty);
    expect(empty.isConnected).toBe(true);
    expect(texts(shown)).toEqual(during);
    type(empty, "y");
    expect(applied(source)).toBe(expected);
  });

  it("writes an empty block with its first composition", async () => {
    const source = "Hello\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    const empty = editing();
    // WebKit puts the marked text where the line break was.
    compose(empty, () => {
      const text = document.createTextNode("臺北");
      empty.replaceChildren(text);
      caret(text, 2);
    });
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(applied(source)).toBe("Hello\n\n臺北\n");
    expect(edits().map((edit) => edit.undoStep)).toEqual(["first"]);
    expect(editing()).toBe(empty);
    expect(empty.textContent).toBe("臺北");
    expect(empty.matches(pageOnly)).toBe(false);
    type(empty, "市");
    expect(applied(source)).toBe("Hello\n\n臺北市\n");
  });

  it.each(["臺北", "臺🎉", "臺"])("applies Backspace before the first composition timer for %s", async (commit) => {
    const source = "Hello\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    const empty = editing();
    const text = document.createTextNode(commit);
    compose(empty, () => {
      empty.replaceChildren(text);
      caret(text, commit.length);
    });
    const kept = commit === "臺" ? "" : "臺";
    expect(input(empty, "deleteContentBackward", null, [text, kept.length, text, commit.length])).toBe(true);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(edits()).toHaveLength(2);
    expect(applied(source)).toBe(kept ? "Hello\n\n臺\n" : source);
    expect(editing().textContent).toBe(kept);
    type(editing(), "中");
    expect(applied(source)).toBe("Hello\n\n" + kept + "中\n");
  });

  // The composition is committed, and the page has not read it yet.
  it.each([
    { does: "replaces the range it names", caretAt: 2, range: [0, 1], text: "台", expected: "台北" },
    { does: "goes to the caret", caretAt: 0, range: undefined, text: "新", expected: "新臺北" },
    { does: "goes after the text", caretAt: 2, range: undefined, text: "市", expected: "臺北市" },
  ])("input before the first composition timer $does", async ({ caretAt, range, text, expected }) => {
    const source = "Hello\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    const empty = editing();
    const node = document.createTextNode("臺北");
    compose(empty, () => {
      empty.replaceChildren(node);
      caret(node, caretAt);
    });
    input(empty, range ? "insertReplacementText" : "insertText", text, range && [node, range[0], node, range[1]]);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(applied(source)).toBe(`Hello\n\n${expected}\n`);
    expect(editing().textContent).toBe(expected);
    expect(edits().map((edit) => edit.undoStep)).toEqual(["first", undefined]);
  });

  it("starts the block with input after a first composition that wrote nothing", async () => {
    const source = "Hello\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    compose(editing(), () => editing().replaceChildren());
    type(editing(), "x");
    expect(applied(source)).toBe("Hello\n\nx\n");
    expect(edits()).toHaveLength(1);
  });

  it("writes a waiting break with the composition after it", async () => {
    const source = "Hello\n";
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    key(paragraph, "Enter", { shiftKey: true });
    compose(paragraph, () => {
      const line = paragraph.querySelector(`br${pageOnly}[data-text-edit-page-only="line"]`)!;
      const text = document.createTextNode("臺");
      line.replaceWith(text);
      caret(text, 1);
    });
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(applied(source)).toBe("Hello\\\n臺\n");
    expect(edits()[0].undoStep).toBe("first");
    expect(paragraph.textContent).toBe("Hello\n臺");
    expect(paragraph.querySelectorAll(pageOnly)).toHaveLength(0);
  });

  it("drops an empty block and its marked text when the session ends in a composition", async () => {
    await render(1, "Hello\n");
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    const empty = editing();
    empty.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    empty.replaceChildren("ㄊㄞˊ");
    empty.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(empty.isConnected).toBe(false);
    expect(texts("p")).toEqual(["Hello"]);
    expect(edits()).toEqual([]);
  });

  it("leaves keys in a composition and with Command to the input method and the menu", async () => {
    await render(1, "Hello\n");
    press(block("p"));
    caret(block("p").firstChild!, 2);
    expect(key(block("p"), "Enter", { isComposing: true })).toBe(false);
    expect(key(block("p"), "Enter", { metaKey: true })).toBe(false);
    expect(key(block("p"), "Backspace", { isComposing: true })).toBe(false);
    expect(edits()).toEqual([]);
  });

  it("refuses Return and Shift-Return in a table cell", async () => {
    await render(1, "| a | b |\n| - | - |\n| cell | d |\n");
    const cell = block("td");
    press(cell);
    caret(cell.firstChild!, 2);
    expect(key(cell, "Enter")).toBe(true);
    expect(key(cell, "Enter", { shiftKey: true })).toBe(true);
    expect(edits()).toEqual([]);
    expect(cell.textContent).toBe("cell");
  });

  it("maps Return and Shift-Return that are not keys to the same edits", async () => {
    const source = "Helloworld\n";
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    expect(input(block("p"), "insertParagraph")).toBe(true);
    expect(applied(source)).toBe("Hello\n\nworld\n");
    caret(editing().firstChild!, 2);
    expect(input(editing(), "insertLineBreak")).toBe(true);
    expect(applied(source)).toBe("Hello\n\nwo\\\nrld\n");
  });
});
