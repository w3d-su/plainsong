import { describe, expect, it, vi } from "vitest";
import type { TextEditReference } from "../src/bridge";
import { SegmentedRenderer } from "../src/segmented-render";
import { applied, block, caret, caretPlace, compose, edits, input, press, render, type, usePreviewPage } from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.2, §2.5, §2.6 (gates PT6 and PT11): the editing
// session in the page. text-edit-session-edges.test.ts has pending whitespace,
// compositions, islands and formatting boundaries.

usePreviewPage();

const source = "# Title\n\nHello **bold** end\n\nTail [link](https://e.com) text\n";

describe("preview text edit session", () => {
  it("stays off until the App turns it on", async () => {
    await render(1, source, { textEditing: false });
    press(block("p"));
    expect(block("p").hasAttribute("contenteditable")).toBe(false);

    window.PlainsongBridge.receive({ name: "setTheme", payload: { theme: "light", allowRemoteImages: false, textEditing: true } });
    press(block("p"));
    expect(block("p").getAttribute("contenteditable")).toBe("plaintext-only");

    window.PlainsongBridge.receive({ name: "setTheme", payload: { theme: "light", allowRemoteImages: false } });
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
  });

  it.each([0, 1])("discards optimistic text on disable after %i accepted edits", async (accepted) => {
    const rest = "\n\n" + "Another paragraph with several words.\n\n".repeat(120);
    await render(1, "Hello" + rest);
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    type(paragraph, "ab");
    expect(edits()).toHaveLength(2);
    expect(paragraph.textContent).toBe("Helloab");
    const settings = { theme: "light", allowRemoteImages: false };
    window.PlainsongBridge.receive({ name: "setTheme", payload: { ...settings, textEditing: false } });
    const text = accepted ? "Helloa" : "Hello";
    await render(2, text + rest, {
      textEditing: false,
      textEdit: accepted ? { renderID: 1, sequence: 1 } : undefined,
    });
    expect(block("p").textContent).toBe(text);
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
    window.PlainsongBridge.receive({ name: "setTheme", payload: { ...settings, textEditing: true } });
    press(block("p"));
    caret(block("p").firstChild!, text.length);
    type(block("p"), "Z");
    expect(edits().at(-1)).toMatchObject({ renderID: 2, sequence: 1, offset: text.length, replacement: "Z" });
  });

  it("waits for the reset render on rapid re-enable, even before the first edit", async () => {
    await render(1, "Hello");
    press(block("p"));
    for (const textEditing of [false, true]) {
      window.PlainsongBridge.receive({ name: "setTheme", payload: { theme: "light", allowRemoteImages: false, textEditing } });
    }
    press(block("p"));
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
    expect(edits()).toEqual([]);
    await render(2, "Hello");
    press(block("p"));
    caret(block("p").firstChild!, 5);
    type(block("p"), "!");
    expect(edits()).toMatchObject([{ renderID: 2, sequence: 1, offset: 5, replacement: "!" }]);
  });

  it.each(["insertFromPaste", "composition"])("sends whole scalars through %s and continues the chain", async (method) => {
    const source = "前🎉\n\na😀𠀀b";
    await render(1, source);
    const paragraph = block("p:last-of-type");
    press(paragraph);
    const text = paragraph.firstChild as Text;
    document.getSelection()!.setBaseAndExtent(text, 1, text, 5);
    if (method === "composition") {
      compose(paragraph, () => {
        text.data = "a😁𤀀b";
        caret(text, 3);
      });
      // An input-method Return reads the commit before its timer and adds no paragraph.
      expect(input(paragraph, "insertParagraph")).toBe(true);
    } else {
      expect(input(paragraph, method, "😁𤀀", [text, 1, text, 5])).toBe(true);
    }
    expect(edits()).toMatchObject([{
      renderID: 1, sequence: 1, offset: 6, length: 4, expected: "😀𠀀", replacement: "😁𤀀",
    }]);
    expect(paragraph.textContent).toBe("a😁𤀀b");
    caret(paragraph.firstChild!, 5);
    type(paragraph, "!");
    expect(applied(source)).toBe("前🎉\n\na😁𤀀!b");
  });

  it("sends typed characters as a chain of source edits and shows them at once", async () => {
    await render(4, source, { version: 7 });
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild!;
    caret(text, 5);
    type(paragraph, "!?");

    expect(paragraph.textContent).toBe("Hello!? bold end");
    expect(caretPlace()).toEqual({ text: "Hello!? ", offset: 7 });
    const offset = source.indexOf("Hello") + 5;
    expect(edits()).toEqual([
      { renderID: 4, version: 7, sequence: 1, offset, length: 0, replacement: "!", expected: "" },
      { renderID: 4, version: 7, sequence: 2, offset: offset + 1, length: 0, replacement: "?", expected: "" },
    ]);
  });

  it("types inside the formatting the caret is in, and escapes Markdown", async () => {
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    const bold = paragraph.querySelector("strong")!.firstChild!;
    caret(bold, 4);
    type(paragraph, "!");
    expect(paragraph.querySelector("strong")!.textContent).toBe("bold!");
    expect(edits()[0]).toMatchObject({ offset: source.indexOf("bold") + 4, replacement: "!" });

    // The asterisk that would close emphasis is escaped; the page shows what was typed.
    caret(paragraph.lastChild!, 4);
    type(paragraph, " *x*");
    expect(paragraph.textContent).toBe("Hello bold! end *x*");
    expect(edits().map((edit) => edit.replacement)).toEqual(["!", " *", "x", "\\*"]);
  });

  it("deletes the range WebKit names and refuses what is not text", async () => {
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild!;
    caret(text, 5);
    expect(input(paragraph, "deleteContentBackward", null, [text, 4, text, 5])).toBe(true);
    expect(paragraph.textContent).toBe("Hell bold end");
    expect(edits()).toEqual([expect.objectContaining({ offset: source.indexOf("Hello") + 4, length: 1, replacement: "", expected: "o" })]);

    // Return and Shift-Return are text-edit-session-structure.test.ts's.
    for (const refused of ["formatBold", "historyUndo", "insertFromDrop"]) {
      expect(input(paragraph, refused, refused === "insertFromDrop" ? "x" : null), refused).toBe(true);
    }
    // Across formatting: no source edit shows it.
    const bold = paragraph.querySelector("strong")!.firstChild!;
    expect(input(paragraph, "deleteContentBackward", null, [text, 3, bold, 2])).toBe(true);
    expect(paragraph.textContent).toBe("Hell bold end");
    expect(edits()).toHaveLength(1);
  });

  it("keeps a space Markdown would drop in the page until the next character", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    type(paragraph, " ");
    expect(edits()).toEqual([]);
    expect(paragraph.textContent).toBe("Hello\u00A0");
    type(paragraph, "w");
    expect(paragraph.textContent).toBe("Hello w");
    expect(edits()).toEqual([expect.objectContaining({ offset: 5, replacement: " w" })]);

    // Left pending, the space goes when the session ends.
    type(paragraph, " ");
    expect(paragraph.textContent).toBe("Hello w\u00A0");
    paragraph.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    expect(paragraph.textContent).toBe("Hello w");
    expect(paragraph.hasAttribute("contenteditable")).toBe(false);
  });

  it("reads a composition when it ends", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild as Text;
    caret(text, 5);
    paragraph.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    // WebKit writes the marked text itself and its input events cannot be cancelled.
    text.data = "Helloㄊㄞˊ";
    expect(input(paragraph, "insertCompositionText", "ㄊㄞˊ")).toBe(false);
    expect(edits()).toEqual([]);
    text.data = "Hello臺";
    caret(text, 6);
    paragraph.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true, data: "臺" }));
    // A Return that reaches the page before the composition is read is cancelled.
    expect(input(paragraph, "insertParagraph")).toBe(true);
    await vi.waitFor(() => expect(edits()).toEqual([expect.objectContaining({ offset: 5, length: 0, replacement: "臺" })]));
    expect(paragraph.textContent).toBe("Hello臺");
  });

  it("preserves selected text until a paste has readable plain text", async () => {
    await render(1, "a😀b");
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild!;
    document.getSelection()!.setBaseAndExtent(text, 1, text, 3);
    const paste = (plain: string) => {
      const event = new InputEvent("beforeinput", { bubbles: true, cancelable: true, inputType: "insertFromPaste", data: "" });
      Object.defineProperty(event, "dataTransfer", {
        value: { getData: (format: string) => format === "text/plain" ? plain : "<img>" },
      });
      paragraph.dispatchEvent(event);
      expect(event.defaultPrevented).toBe(true);
    };
    for (const data of ["", null]) expect(input(paragraph, "insertFromPaste", data)).toBe(true);
    paste("");
    expect(edits()).toEqual([]);
    expect(paragraph.textContent).toBe("a😀b");
    expect(document.getSelection()!.toString()).toBe("😀");
    paste("😁");
    expect(edits()).toMatchObject([{ sequence: 1, offset: 1, length: 2, expected: "😀", replacement: "😁" }]);
  });

  it("puts pasted lines on one line", async () => {
    await render(1, "Hello\n");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    expect(input(paragraph, "insertFromPaste", ", a\nb\tc")).toBe(true);
    expect(paragraph.textContent).toBe("Hello, a b c");
  });

  it("leaves the block alone in a render of its own edits and ends on any other", async () => {
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    const text = paragraph.firstChild!;
    caret(text, 5);
    type(paragraph, "!?");
    const first = `${source.slice(0, 14)}!${source.slice(14)}`;
    const second = `${source.slice(0, 14)}!?${source.slice(14)}`;
    const named = (sequence: number): TextEditReference => ({ renderID: 1, sequence });

    // The render of the first edit arrives after the second was typed.
    await render(2, first, { textEdit: named(1) });
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(paragraph.textContent).toBe("Hello!? bold end");
    expect(paragraph.firstChild).toBe(text);
    await render(3, second, { textEdit: named(2) });
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(caretPlace()).toEqual({ text: "Hello!? ", offset: 7 });

    // The chain goes on from the render it started with.
    type(paragraph, "x");
    expect(edits().at(-1)).toMatchObject({ renderID: 1, version: 1, sequence: 3, offset: 16, replacement: "x" });

    // A change the preview did not make: the session ends and the page shows the render.
    await render(4, source.replace("Hello", "Howdy"));
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
    expect(block("p").textContent).toBe("Howdy bold end");
    press(block("p"));
    caret(block("p").firstChild!, 5);
    type(block("p"), "!");
    expect(edits().at(-1)).toMatchObject({ renderID: 4, version: 4, sequence: 1 });
  });

  it("skips the unchanged source at sequence zero during writer activation", async () => {
    await render(1, "A");
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 1);
    type(paragraph, "臺");
    await render(2, "A", { textEdit: { renderID: 1, sequence: 0 } });
    expect(paragraph.textContent).toBe("A臺");
    type(paragraph, "北");
    expect(edits().at(-1)).toMatchObject({ renderID: 1, version: 1, sequence: 2, offset: 2 });
    await render(3, "A臺北", { textEdit: { renderID: 1, sequence: 2 } });
    expect(block("p")).toBe(paragraph);
    expect(paragraph.textContent).toBe("A臺北");
  });

  it("does not show a render of an edit the page has since built on", async () => {
    await render(1, source);
    const [first, second] = [block("p"), block("p:last-of-type")];
    press(first);
    caret(first.firstChild!, 5);
    type(first, "!");
    press(second);
    caret(second.firstChild!, 4);
    type(second, "?");
    second.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    const afterFirst = `${source.slice(0, 14)}!${source.slice(14)}`;

    // Shown, this render would take the second block back to the text before its edit.
    await render(2, afterFirst, { textEdit: { renderID: 1, sequence: 1 } });
    expect(second.textContent).toBe("Tail? link text");

    const afterSecond = afterFirst.replace("Tail", "Tail?");
    await render(3, afterSecond, { textEdit: { renderID: 1, sequence: 2 } });
    expect(first.textContent).toBe("Hello! bold end");
    expect(second.textContent).toBe("Tail? link text");
  });

  it("keeps an edited heading, whose id changes with its text", async () => {
    await render(1, "# Title\n\nBody\n");
    const heading = block("h1");
    press(heading);
    caret(heading.firstChild!, 5);
    type(heading, "s");
    await render(2, "# Titles\n\nBody\n", { textEdit: { renderID: 1, sequence: 1 } });
    expect(block("h1")).toBe(heading);
    expect(heading.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(heading.id).toBe("plainsong-heading-titles");
    expect(document.querySelectorAll("#preview-root h1")).toHaveLength(1);

    // A paragraph has no id of its own, and is left without one.
    press(block("p"));
    caret(block("p").firstChild!, 4);
    type(block("p"), "!");
    await render(3, "# Titles\n\nBody!\n", { textEdit: { renderID: 1, sequence: 2 } });
    expect(block("p").getAttributeNames().sort()).toEqual(["contenteditable", "data-line"]);
    expect(heading.hasAttribute("contenteditable")).toBe(false);
  });

  it("keeps the edited block when only a part of a long document is patched", async () => {
    const section = (index: number) =>
      `## Section ${index}\n\n${`Paragraph ${index} has ordinary words to fill a segment. `.repeat(12)}\n\nEnd ${index}.\n\n`;
    const long = Array.from({ length: 12 }, (_, index) => section(index)).join("");
    const segmented = new SegmentedRenderer("md");
    await segmented.render(long);
    expect(segmented.assembledSegmentCount).toBeGreaterThan(2);
    await render(1, long);
    const heading = Array.from(document.querySelectorAll<HTMLElement>("#preview-root h2"))[6];
    const paragraph = heading.nextElementSibling as HTMLElement;
    press(paragraph);
    caret(paragraph.firstChild!, 9);
    type(paragraph, "!");
    const offset = long.indexOf("Paragraph 6") + 9;
    expect(edits()).toEqual([expect.objectContaining({ offset, replacement: "!" })]);
    const edited = `${long.slice(0, offset)}!${long.slice(offset)}`;
    await render(2, edited, { textEdit: { renderID: 1, sequence: 1 } });
    expect(heading.nextElementSibling).toBe(paragraph);
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(paragraph.textContent!.startsWith("Paragraph! 6 has")).toBe(true);

    // The heading of the same part is edited next, and a later part changes with it.
    press(heading);
    caret(heading.firstChild!, 9);
    type(heading, "x");
    const headingOffset = edited.indexOf("## Section 6") + 12;
    const next = `${edited.slice(0, headingOffset)}x${edited.slice(headingOffset)}`;
    await render(3, next, { textEdit: { renderID: 1, sequence: 2 } });
    expect(Array.from(document.querySelectorAll("#preview-root h2"))[6]).toBe(heading);
    expect(heading.id).toBe("plainsong-heading-section-6x");
    expect(heading.getAttribute("contenteditable")).toBe("plaintext-only");
    expect(paragraph.hasAttribute("contenteditable")).toBe(false);
  });

  it("opens a link and edits nothing in an island", async () => {
    await render(1, "See [link](https://e.com) and `code`\n\n```\nfenced\n```\n");
    const link = block("a");
    press(link.firstChild!.parentElement!);
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
    press(block("p code"));
    expect(block("p").hasAttribute("contenteditable")).toBe(false);
    press(block("pre code"));
    expect(document.querySelector("[contenteditable]")).toBeNull();
  });

  it("ends when the focus leaves the block or another block is pressed", async () => {
    await render(1, source);
    const [first, second] = [block("p"), block("p:last-of-type")];
    press(first);
    press(second);
    expect(first.hasAttribute("contenteditable")).toBe(false);
    expect(second.getAttribute("contenteditable")).toBe("plaintext-only");
    second.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(document.querySelector("[contenteditable]")).toBeNull();
  });
});

// `project-reference.md` §7.2: with `preserve` a soft line break shows as `<br>`.
describe("preview text edit session: preserved line breaks", () => {
  it("edits each line of a paragraph, on the side of the break the caret is", async () => {
    const lines = "line one\nline two\n";
    await render(1, lines, { lineBreaks: "preserve" });
    const paragraph = block("p");
    expect(paragraph.innerHTML).toBe("line one<br>\nline two");
    press(paragraph);
    expect(paragraph.getAttribute("contenteditable")).toBe("plaintext-only");
    caret(paragraph.firstChild!, 8);
    type(paragraph, "A");
    caret(paragraph.lastChild!, 1);
    type(paragraph, "B");
    expect(paragraph.innerHTML).toBe("line oneA<br>\nBline two");
    expect(edits().map(({ offset, replacement }) => ({ offset, replacement }))).toEqual([
      { offset: 8, replacement: "A" },
      { offset: 10, replacement: "B" },
    ]);
    // The break itself is not text: deleting across it is refused, as at a hard break.
    expect(input(paragraph, "deleteContentBackward", null, [paragraph.firstChild!, 9, paragraph.lastChild!, 1])).toBe(true);
    expect(edits()).toHaveLength(2);
  });

  it("ends when a render shows soft line breaks another way, so no block keeps the old way", async () => {
    const list = "- item\n  - nested a\n    nested b\n";
    await render(1, list);
    const item = block("li");
    press(item);
    caret(item.firstChild!, 4);
    type(item, "X");
    // The App renders the same text again after the setting changes, named after the chain.
    await render(2, list.replace("item", "itemX"), { lineBreaks: "preserve", textEdit: { renderID: 1, sequence: 1 } });
    expect(item.hasAttribute("contenteditable")).toBe(false);
    expect(item.querySelector("li")!.innerHTML).toBe("nested a<br>\nnested b");
    // The block is edited with the page's setting from then on.
    press(item.querySelector("li")!);
    expect(item.querySelector("li")!.getAttribute("contenteditable")).toBe("plaintext-only");
  });
});
