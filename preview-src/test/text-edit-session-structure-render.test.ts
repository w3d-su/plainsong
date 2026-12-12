import { describe, expect, it } from "vitest";
import {
  applied, block, caret, editing, edits, input, key, pageOnly, press, render, type, usePreviewPage,
} from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.10 (gate PT13): what the structure keys showed stays
// where it is through the render that follows, and the caret stays in the block being
// edited. The keys alone are text-edit-session-structure.test.ts's.

usePreviewPage();

/** The elements `selector` names, by their text, with a block in the page only as `·`. */
function shown(selector: string): string[] {
  return Array.from(document.querySelectorAll(`#preview-root ${selector}`), (element) =>
    element.matches(pageOnly) ? "·" : element.textContent?.trim() ?? "");
}

function caretIn(element: Element): boolean {
  const focus = document.getSelection()?.focusNode;
  return !!focus && element.contains(focus);
}

describe("preview text edit structure keys through renders", () => {
  it.each([
    ["A\n\nBee\n", "p", "> *", ["A", "·", "zBee"], "A\n\nz!Bee\n"],
    ["- A\n- Bee\n", "li", "li", ["A", "·", "zBee"], "- A\n- z!Bee\n"],
  ])("keeps the empty block Return put before the block, and the caret: %j", async (source, selector, siblings, expected, typed) => {
    await render(1, source);
    const edited = document.querySelectorAll<HTMLElement>(`#preview-root ${selector}`)[1];
    press(edited);
    caret(edited.firstChild!, 0);
    key(edited, "Enter");
    type(edited, "z");
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(shown(siblings)).toEqual(expected);
    expect(editing()).toBe(edited);
    expect(caretIn(edited)).toBe(true);
    type(edited, "!");
    expect(applied(source)).toBe(typed);
  });

  it("keeps the empty block before the block through the render of a line break in it", async () => {
    const source = "A\n\nBee bee\n";
    await render(1, source);
    const edited = document.querySelectorAll<HTMLElement>("#preview-root p")[1];
    press(edited);
    caret(edited.firstChild!, 0);
    key(edited, "Enter");
    caret(edited.firstChild!, 3);
    key(edited, "Enter", { shiftKey: true });
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(shown("> *")).toEqual(["A", "·", "Bee\nbee"]);
    expect(editing()).toBe(edited);
    expect(caretIn(edited)).toBe(true);
    type(edited, "!");
    expect(applied(source)).toBe("A\n\nBee\\\n!bee\n");
  });

  it("keeps the paragraph a heading was split into, and the caret, when the heading's anchor changes", async () => {
    const source = "# Title\n\nnext\n";
    await render(1, source);
    press(block("h1"));
    caret(block("h1").firstChild!, 2);
    key(block("h1"), "Enter");
    const second = editing();
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(shown("> *")).toEqual(["Ti", "tle", "next"]);
    expect(editing()).toBe(second);
    expect(caretIn(second)).toBe(true);
    type(second, "!");
    expect(applied(source)).toBe("# Ti\n\n!tle\n\nnext\n");
  });

  it("keeps the empty block after a heading in its place when the heading's anchor changes", async () => {
    const source = "# Title\n\nnext\n";
    await render(1, source);
    press(block("h1"));
    caret(block("h1").firstChild!, 5);
    type(block("h1"), "s");
    key(block("h1"), "Enter");
    const empty = editing();
    // The render of the typing comes while the empty block is shown.
    await render(2, applied(source), { textEdit: { renderID: 1, sequence: 1 } });
    expect(shown("> *")).toEqual(["Titles", "·", "next"]);
    expect(editing()).toBe(empty);
    type(empty, "z");
    const filled = editing();
    expect(applied(source)).toBe("# Titles\n\nz\n\nnext\n");
    await render(3, applied(source), { textEdit: { renderID: 1, sequence: 2 } });
    expect(shown("> *")).toEqual(["Titles", "z", "next"]);
    expect(editing()).toBe(filled);
    expect(caretIn(filled)).toBe(true);
  });

  it.each([
    ["Enter", {}, "He\n\nllo\n"],
    ["Enter", { shiftKey: true }, "He\\\nllo\n"],
  ])("acts at the caret after it left a waiting break: %s %j", async (name, init, expected) => {
    const source = "Hello\n";
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    key(paragraph, "Enter", { shiftKey: true });
    // The caret moves into the text, and the key is pressed there.
    caret(paragraph.firstChild!, 2);
    key(paragraph, name, init);
    expect(applied(source)).toBe(expected);
    expect(document.querySelector(`#preview-root ${pageOnly}`)).toBeNull();
  });

  it.each([
    ["p\n\nx\n", "p", "p\n\nx\n\nxy\n"],
    ["> p\n>\n> x\n", "blockquote > p", "> p\n>\n> x\n>\n> xy\n"],
  ])("edits the block pressed after a block was written before it, before the render: %j", async (source, selector, expected) => {
    await render(1, source);
    const old = document.querySelectorAll<HTMLElement>(`#preview-root ${selector}`)[1];
    press(old);
    caret(old.firstChild!, 0);
    key(old, "Enter");
    press(old.previousElementSibling!);
    type(editing(), "x");
    // The block pressed has the text of the one written before it.
    press(old);
    expect(editing()).toBe(old);
    caret(old.firstChild!, 1);
    type(old, "y");
    expect(applied(source)).toBe(expected);
  });

  it("edits the block after a first paragraph written again, before the render", async () => {
    const source = "a\n\nb\n";
    await render(1, source);
    const first = block("p");
    press(first);
    caret(first.firstChild!, 1);
    input(first, "deleteContentBackward", null, [first.firstChild!, 0, first.firstChild!, 1]);
    type(first, "c");
    expect(applied(source)).toBe("c\n\nb\n");
    const second = document.querySelectorAll<HTMLElement>("#preview-root p")[1];
    press(second);
    expect(editing()).toBe(second);
    caret(second.firstChild!, 1);
    type(second, "!");
    expect(applied(source)).toBe("c\n\nb!\n");
    expect(edits()).toHaveLength(3);
  });
});
