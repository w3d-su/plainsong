import { describe, expect, it, vi } from "vitest";
import { applied, caret, edits, input, key, press, render, type, usePreviewPage } from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.2 and §2.6: the session finds a block in the source
// by its line, so a render of the session's own edits gives the block it leaves alone, and
// the blocks nested in it, the render's lines as it does every other element.

usePreviewPage();

function elements(selector: string): HTMLElement[] {
  return Array.from(document.querySelectorAll<HTMLElement>(`#preview-root ${selector}`));
}

function lines(...blocks: Element[]): Array<string | null> {
  return blocks.map((block) => block.getAttribute("data-line"));
}

/** Deletes the soft line breaks of a paragraph or item whose own text is `a\nb\nc`. */
function joinLines(block: HTMLElement) {
  press(block);
  const text = block.firstChild!;
  caret(text, 4);
  expect(input(block, "deleteContentBackward", null, [text, 1, text, 4])).toBe(true);
  expect(block.firstChild!.textContent).toMatch(/^ac/);
}

describe("preview text edit session lines", () => {
  it("gives the block a render leaves alone the render's line", async () => {
    await render(1, "a\nb\nc\n\nsame\n\nsameX\n");
    const [first, second, third] = elements("p");
    joinLines(first);
    press(second);
    caret(second.firstChild!, 4);
    type(second, "X");
    await render(2, "ac\n\nsameX\n\nsameX\n", { textEdit: { renderID: 1, sequence: 2 } });
    expect(second.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(lines(first, second, third)).toEqual(["1", "3", "5"]);

    // Line 5 holds the next paragraph, of the same text.
    second.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    press(second);
    caret(second.firstChild!, 5);
    type(second, "!");
    expect(edits().at(-1)).toMatchObject({ sequence: 3, offset: 9, length: 0, replacement: "!" });
  });

  it("gives the blocks nested in it the render's lines", async () => {
    await render(1, "a\nb\nc\n\n- parent\n  - same\n- other\n- same\n");
    const [parent, nested, other, later] = elements("li");
    joinLines(elements("p")[0]);
    press(parent);
    caret(parent.firstChild!, 6);
    type(parent, "!");
    await render(2, "ac\n\n- parent!\n  - same\n- other\n- same\n", { textEdit: { renderID: 1, sequence: 2 } });
    expect(parent.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(lines(parent, parent.querySelector("ul")!, nested, other, later)).toEqual(["3", "4", "4", "5", "6"]);

    // A press in the nested item while its parent is edited: line 6 holds the last item.
    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 3, offset: 22, length: 0, replacement: "Z" });
  });

  it("gives the blocks nested in it the lines its own edit moved", async () => {
    await render(1, "- a\n  b\n  c\n  - same\n- same\n");
    const [parent, nested, later] = elements("li");
    joinLines(parent);
    expect(edits()).toEqual([expect.objectContaining({ offset: 3, length: 7, replacement: "" })]);
    await render(2, "- ac\n  - same\n- same\n", { textEdit: { renderID: 1, sequence: 1 } });
    expect(lines(parent, nested, later)).toEqual(["1", "2", "3"]);

    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 2, offset: 13, length: 0, replacement: "Z" });
  });

  it.each(["\n", "\r\n", "\r"])("keeps the nested target through Shift-Return with %j", async (ending) => {
    const source = ["- hello world", "  - same", "- same", ""].join(ending);
    await render(1, source);
    const [parent, nested, later] = elements("li");
    press(parent);
    caret(parent.firstChild!, 6);
    expect(key(parent, "Enter", { shiftKey: true })).toBe(true);
    const split = ["- hello\\", "  world", "  - same", "- same", ""].join(ending);
    expect(applied(source)).toBe(split);
    await render(2, split, { textEdit: { renderID: 1, sequence: 1 } });
    expect(lines(parent, nested, later)).toEqual(["1", "3", "4"]);
    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(applied(source)).toBe(split.replace("  - same", "  - sameZ"));
  });

  for (const [name, committed, caretAfter, edit] of [
    ["typed", "ac臺", 3, { offset: 4, length: 0, replacement: "臺" }],
    // The item's children go back, with the render's lines, before the change is applied.
    ["that replaced text", "a臺", 2, { offset: 3, length: 1, replacement: "臺" }],
  ] as const) {
    it(`keeps a composition ${name} across a render that moves the lines of the blocks nested in it`, async () => {
      await render(1, "- a\n  b\n  c\n  - same\n- same\n");
      const parent = elements("li")[0];
      joinLines(parent);
      parent.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
      await render(2, "- ac\n  - same\n- same\n", { textEdit: { renderID: 1, sequence: 1 } });
      const text = parent.firstChild as Text;
      text.data = committed + text.data.slice(2);
      caret(text, caretAfter);
      expect(input(parent, "insertCompositionText", "x")).toBe(false);
      parent.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(edits().at(-1)).toMatchObject({ sequence: 2, ...edit });
      expect(lines(...elements("li"))).toEqual(["1", "2", "3"]);
    });
  }

  it("puts back the blocks nested in it with the render's lines when it drops marked text", async () => {
    await render(1, "- a\n  b\n  c\n  - same\n- same\n");
    const parent = elements("li")[0];
    joinLines(parent);
    parent.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    await render(2, "- ac\n  - same\n- same\n", { textEdit: { renderID: 1, sequence: 1 } });
    const text = parent.firstChild as Text;
    text.data = "acㄊ" + text.data.slice(2);
    parent.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(lines(...elements("li"))).toEqual(["1", "2", "3"]);

    const nested = elements("li")[1];
    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 2, offset: 13, length: 0, replacement: "Z" });
  });

  async function emptyLooseItem(ending: string, tail: string[] = []) {
    const source = ["a", "b", "c", "", "-", "  one", "", "- two", ...tail, ""].join(ending);
    await render(1, source);
    joinLines(elements("p")[0]);
    const [item, other] = elements("li");
    const paragraph = item.querySelector("p")!;
    expect(lines(item, paragraph)).toEqual(["5", "6"]);
    press(paragraph);
    const text = paragraph.firstChild!;
    caret(text, 3);
    expect(input(paragraph, "deleteContentBackward", null, [text, 0, text, 3])).toBe(true);
    const empty = ["ac", "", "-", "  ", "", "- two", ...tail, ""].join(ending);
    expect(applied(source)).toBe(empty);
    const { textEditGuard } = await import("../src/text-edit-guard");
    expect(textEditGuard.active).toMatchObject({ kind: "empty", plan: { marker: { tag: "li", line: 3, ordinal: 0 } } });
    await render(2, empty, { textEdit: { renderID: 1, sequence: 2 } });
    expect(elements("li")[0]).toBe(item);
    expect(lines(item, other)).toEqual(["3", "6"]);
    expect(item.getAttribute("contenteditable")).toBe("plaintext-only");
    return { source, empty, item };
  }

  it.each(["\n", "\r\n", "\r"])("tracks the marker when a loose paragraph starts on the next line with %j", async (ending) => {
    const { source, empty, item } = await emptyLooseItem(ending);
    type(item, "X");
    expect(applied(source)).toBe(empty.replace(`  ${ending}`, `  X${ending}`));
  });

  it.each(["\n", "\r\n", "\r"])("drops only the empty loose item's marker on Backspace with %j", async (ending) => {
    const { source, item } = await emptyLooseItem(ending, ["", "- three"]);
    key(item, "Backspace");
    expect(applied(source)).toBe(["ac", "", "- two", "", "- three", ""].join(ending));
    expect(edits().at(-1)).toMatchObject({ sequence: 3, undoStep: "own" });
  });

  it("keeps the empty marker when removing it would tighten the remaining list", async () => {
    const { source, item, empty } = await emptyLooseItem("\n");
    key(item, "Backspace");
    expect(applied(source)).toBe(empty);
    expect(elements("li")[0]).toBe(item);
    expect(edits()).toHaveLength(2);
  });

  for (const [name, hold] of [
    ["pending whitespace", (item: HTMLElement) => type(item, " ")],
    ["marked text", (item: HTMLElement) => {
      item.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
      (item.firstChild as Text).appendData("ㄊ");
    }],
  ] as const) {
    it(`ends when the render's block has other nested blocks, and shows that block over ${name}`, async () => {
      await render(1, "- Hello\n  - nested\n");
      const item = elements("li")[0];
      press(item);
      caret(item.firstChild!, 5);
      type(item, "!?");
      hold(item);
      await render(2, "- Hello!\n", { textEdit: { renderID: 1, sequence: 1 } });
      expect(item.hasAttribute("contenteditable")).toBe(true);
      const { textEditGuard } = await import("../src/text-edit-guard");
      const stable = textEditGuard.active?.composition?.snapshot ?? item;
      stable.querySelector("ul")!.remove();
      await render(3, "- Hello!?\n  - nested\n", { textEdit: { renderID: 1, sequence: 2 } });
      expect(elements("li")[0]).toBe(item);
      expect(item.hasAttribute("contenteditable")).toBe(false);
      expect(item.firstChild!.textContent).toBe("Hello!?\n");
      expect(lines(...elements("li"))).toEqual(["1", "2"]);
      expect(textEditGuard.block).toBeUndefined();
    });
  }
});

describe("preview text edit session lines in a document patched by segments", () => {
  // Long enough to be rendered in segments (segmented-render.ts): a render parses only the
  // segments it changed, and shifts the lines of the ones after them.
  const prose = Array.from({ length: 12 }, (_, index) => `Filler ${index + 1}: ${"plain words ".repeat(30)}`).join("\n\n");

  /** Renders `text`, and returns the HTML the page parsed for it. */
  async function renderParsing(renderID: number, text: string, sequence: number): Promise<string> {
    const parse = vi.spyOn(Element.prototype, "innerHTML", "set");
    try {
      await render(renderID, text, { textEdit: { renderID: 1, sequence } });
      return parse.mock.calls.map(([html]) => html).join("");
    } finally {
      parse.mockRestore();
    }
  }

  it("gives the block a segment patch skips, and the blocks nested in it, the render's lines", async () => {
    await render(1, `a\nb\nc\n\n- parent\n  - same\n- other\n- same\n\n${prose}\n\n- Tail\n`);
    const [parent, nested, other, later] = elements("li");
    joinLines(elements("p")[0]);
    press(parent);
    caret(parent.firstChild!, 6);
    type(parent, "!");
    const text = `ac\n\n- parent!\n  - same\n- other\n- same\n\n${prose}\n\n- Tail\n`;
    const parsed = await renderParsing(2, text, 2);
    expect(parsed).toContain("parent!");
    expect(parsed).not.toContain(">Tail<");
    const tail = String(text.split("\n").indexOf("- Tail") + 1);
    expect(lines(parent, parent.querySelector("ul")!, nested, other, later, elements("li").at(-1)!))
      .toEqual(["3", "4", "4", "5", "6", tail]);

    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 3, offset: 22, length: 0, replacement: "Z" });
  });

  it("does not leave a pairing ID behind when a segment replaces the edited item's list", async () => {
    const source = `- a\n  b\n  c\n- other\n\n${prose}\n`;
    await render(1, source);
    const [item] = elements("li");
    joinLines(item);
    const list = item.parentElement!;
    const changed = document.createElement("ol");
    changed.append(...list.childNodes);
    list.replaceWith(changed);
    const parsed = await renderParsing(2, applied(source), 1);
    expect(parsed).not.toContain("Filler 12");
    expect(item.isConnected).toBe(false);
    expect(elements("ul > li")[0].id).toBe("");
    expect(elements("[contenteditable]")).toEqual([]);
  });

  const modes = [
    ["whole render", "", ""],
    ["same segment", "", `\n${prose}\n`],
    ["suffix shift", `${prose}\n\n`, ""],
  ];
  for (const committed of ["", "臺"]) {
    it.each(modes)(`updates lines restored by WebKit before compositionend (${committed || "cancel"}) in %s`,
      async (_mode, before, after) => {
        const source = `a\nb\nc\n\n${before}- parent\n  - same\n- other\n- same\n${after}`;
        await render(1, source);
        joinLines(elements("p")[0]);
        const [parent, nested] = elements("li");
        press(parent);
        const text = parent.firstChild as Text;
        caret(text, 6);
        parent.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
        const list = parent.querySelector("ul")!;
        const sibling = list.nextSibling;
        list.remove();
        const shifted = applied(source);
        await renderParsing(2, shifted, 1);
        parent.insertBefore(list, sibling);
        text.insertData(6, committed);
        caret(text, 6 + committed.length);
        parent.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
        await new Promise((resolve) => setTimeout(resolve, 0));
        expect(nested.isConnected).toBe(true);
        const line = String(shifted.split("\n").indexOf("  - same") + 1);
        expect(lines(list, nested)).toEqual([line, line]);
        press(nested);
        caret(nested.firstChild!, 4);
        type(nested, "Z");
        expect(applied(source)).toBe(shifted.replace("parent", "parent" + committed).replace("  - same", "  - sameZ"));
      });
  }

  const cases = modes.flatMap(([mode, before, after]) =>
    ["focusout", "compositionend"].map((event) => ({ mode, before, after, event })));
  it.each(cases)("restores detached lines after $mode and $event", async ({ mode, before, after, event }) => {
    const list = "- parent\n  - same\n- other\n- same\n";
    const source = `a\nb\nc\n\n${before}${list}${after}`;
    await render(1, source);
    joinLines(elements("p")[0]);
    const parent = elements("li")[0];
    press(parent);
    caret(parent.firstChild!, 6);
    parent.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    parent.querySelector("ul")!.remove();
    (parent.firstChild as Text).appendData("ㄊ");
    const text = `ac\n\n${before}${list}${after}`;
    const parsed = await renderParsing(2, text, 1);
    expect(parsed.includes("parent")).toBe(mode !== "suffix shift");
    if (mode === "same segment") expect(parsed).not.toContain("Filler 12");
    expect(parent.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(parent.textContent).toContain("ㄊ");
    expect(parent.querySelector("ul")).toBeNull();
    parent.dispatchEvent(event === "focusout" ? new FocusEvent(event, { bubbles: true })
      : new CompositionEvent(event, { bubbles: true }));
    await new Promise((resolve) => setTimeout(resolve, 0));
    const nested = elements("li")[1];
    expect.soft(nested.dataset.line).toBe(String(text.split("\n").indexOf("  - same") + 1));
    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 2, offset: text.indexOf("  - same") + 8, replacement: "Z" });
    expect(applied(source)).toBe(text.replace("  - same", "  - sameZ"));
  });
  it("puts back a composition's nested blocks with the lines a segment patch shifted", async () => {
    const list = "- parent\n  - same\n- same\n";
    await render(1, `a\nb\nc\n\n${prose}\n\n${list}`);
    joinLines(elements("p")[0]);
    const parent = elements("li")[0];
    press(parent);
    caret(parent.firstChild!, 6);
    parent.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    (parent.firstChild as Text).appendData("ㄊ");
    // The render of the first edit: the list's segment is the one shown, its lines shifted.
    const text = `ac\n\n${prose}\n\n${list}`;
    expect(await renderParsing(2, text, 1)).not.toContain("parent");
    parent.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(parent.textContent).not.toContain("ㄊ");
    const line = (source: string) => String(text.split("\n").indexOf(source) + 1);
    expect(lines(...elements("li"))).toEqual([line("- parent"), line("  - same"), line("- same")]);

    const nested = elements("li")[1];
    press(nested);
    caret(nested.firstChild!, 4);
    type(nested, "Z");
    expect(edits().at(-1)).toMatchObject({ sequence: 2, offset: text.indexOf("  - same") + 8, length: 0, replacement: "Z" });
  });
});
