import { describe, expect, it } from "vitest";
import {
  applied, block, caret, caretPlace, compose, editing, edits, input, key, pageOnly, press, render, texts, type, usePreviewPage,
} from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.10: a paragraph left without text that is the only
// block of what it is in. The source has nothing of it, or only the marker of its block
// quote, so the empty paragraph is in the page only.

usePreviewPage();

/** Deletes all the text of the paragraph, whose text is one text node. */
async function emptyParagraph(source: string): Promise<HTMLElement> {
  await render(1, source);
  const paragraph = block("p");
  press(paragraph);
  const text = paragraph.firstChild!;
  const length = text.textContent!.length;
  caret(text, length);
  expect(input(paragraph, "deleteContentBackward", null, [text, 0, text, length])).toBe(true);
  return paragraph;
}

const renderEdits = (source: string) =>
  render(1 + edits().length, applied(source), { textEdit: { renderID: 1, sequence: edits().length } });

describe.each([
  { name: "the document's only paragraph", source: "Hello\n", emptied: "\n", rest: [], written: "x\n" },
  { name: "a block quote's only paragraph", source: "> only\n\nTail\n", emptied: "> \n\nTail\n", rest: ["Tail"], written: "> x\n\nTail\n" },
])("preview text edit: $name left without text", ({ source, emptied, rest, written }) => {
  it("stays through the render of the deletion, and its next text writes it back", async () => {
    const paragraph = await emptyParagraph(source);
    expect(applied(source)).toBe(emptied);
    expect(edits().map((edit) => edit.undoStep)).toEqual(["own"]);
    expect(paragraph.matches(pageOnly)).toBe(true);
    await renderEdits(source);
    expect(paragraph.isConnected).toBe(true);
    expect(editing()).toBe(paragraph);
    expect(texts("p")).toEqual(["", ...rest]);

    type(paragraph, "x");
    expect(applied(source)).toBe(written);
    expect(edits()[1].undoStep).toBe("first");
    await renderEdits(source);
    expect(editing()).toBe(paragraph);
    expect(texts("p")).toEqual(["x", ...rest]);
    expect(document.querySelector(pageOnly)).toBeNull();
    expect(caretPlace()).toEqual({ text: "x", offset: 1 });
  });

  it.each(["Escape", "blur"])("leaves the page when the session ends before the render: %s", async (how) => {
    const paragraph = await emptyParagraph(source);
    if (how === "Escape") key(paragraph, "Escape");
    else paragraph.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
    expect(paragraph.isConnected).toBe(false);
    expect(texts("p")).toEqual(rest);
    expect(editing()).toBeNull();
    await renderEdits(source);
    expect(texts("p")).toEqual(rest);
    expect(applied(source)).toBe(emptied);
  });

  it.each([false, true])("goes with Backspace, which writes nothing more (after the render: %s)", async (rendered) => {
    const paragraph = await emptyParagraph(source);
    if (rendered) await renderEdits(source);
    expect(key(paragraph, "Backspace")).toBe(true);
    expect(paragraph.isConnected).toBe(false);
    expect(texts("p")).toEqual(rest);
    expect(editing()).toBeNull();
    expect(applied(source)).toBe(emptied);
    expect(edits()).toHaveLength(1);
  });
});

it("fills a loose item when composition removes its last character just before typing", async () => {
  const source = "- a\n\n- next\n";
  await render(1, source);
  const paragraph = block("li p");
  press(paragraph);
  caret(paragraph.firstChild!, 1);
  compose(paragraph, () => {
    paragraph.replaceChildren();
    caret(paragraph, 0);
  });
  type(paragraph, "臺");
  expect(paragraph.isConnected).toBe(false);
  expect(edits().map((edit) => edit.undoStep)).toEqual(["own", "first"]);
  expect(applied(source)).toBe("- 臺\n\n- next\n");
  expect(editing()).toBe(block("li p"));
  expect(texts("li")).toEqual(["臺", "next"]);
  type(editing(), "北");
  expect(applied(source)).toBe("- 臺北\n\n- next\n");
});

it("ignores a press on the ghost removed by an ended composition", async () => {
  const source = "a\n";
  await render(1, source);
  const paragraph = block("p");
  press(paragraph);
  caret(paragraph.firstChild!, 0);
  key(paragraph, "Enter");
  const ghost = paragraph.previousElementSibling!;
  compose(paragraph, () => {
    paragraph.replaceChildren();
    caret(paragraph, 0);
  });
  press(ghost);
  expect(ghost.isConnected).toBe(false);
  expect(editing()).toBe(paragraph);
  type(paragraph, "臺");
  expect(applied(source)).toBe("臺\n");
});
