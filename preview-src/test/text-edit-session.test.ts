import { beforeEach, describe, expect, it, vi } from "vitest";
import type { BridgeMessage, RenderPayload, TextEditReference, TextEditedPayload } from "../src/bridge";

// docs/preview-text-editing-design.md §2.2, §2.5, §2.6 (gates PT6 and PT11): the editing
// session in the page. JSDOM has no editing of its own, so the events are the ones WebKit
// sends; PreviewKit's hosted tests type into the real page.

let messages: BridgeMessage[];

beforeEach(async () => {
  vi.resetModules();
  messages = [];
  document.body.innerHTML = '<main id="preview-root"></main>';
  window.webkit = { messageHandlers: { bridge: {
    postMessage: (message: BridgeMessage) => messages.push(message),
  } } };
  await import("../src/index");
});

async function render(renderID: number, text: string, options: Partial<RenderPayload> = {}) {
  const payload: RenderPayload = {
    renderID, version: renderID, text, fileKind: "md", baseDir: null, assetRootID: "test-root",
    theme: "light", allowRemoteImages: false, textEditing: true, ...options,
  };
  window.PlainsongBridge.receive({ name: "render", payload });
  await vi.waitFor(() => expect(messages.some((message) =>
    message.name === "renderComplete" && message.payload.renderID === renderID)).toBe(true));
}

function edits(): TextEditedPayload[] {
  return messages.flatMap((message) => (message.name === "textEdited" ? [message.payload] : []));
}

function block(selector: string): HTMLElement {
  return document.querySelector<HTMLElement>(`#preview-root ${selector}`)!;
}

/** Presses the pointer on `element`, as a click in its text does before the caret moves. */
function press(element: Element) {
  element.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
}

function caret(node: Node, offset: number) {
  document.getSelection()!.collapse(node, offset);
}

function caretPlace(): { text: string | null; offset: number } {
  const selection = document.getSelection()!;
  return { text: selection.focusNode!.textContent, offset: selection.focusOffset };
}

/** The `beforeinput` WebKit sends. `range` is the target range of a deletion. */
function input(target: Element, inputType: string, data: string | null = null, range?: [Node, number, Node, number]): boolean {
  const event = new InputEvent("beforeinput", { bubbles: true, cancelable: true, inputType, data });
  if (range) {
    const [startContainer, startOffset, endContainer, endOffset] = range;
    Object.defineProperty(event, "getTargetRanges", {
      value: () => [{ startContainer, startOffset, endContainer, endOffset, collapsed: false }],
    });
  }
  target.dispatchEvent(event);
  return event.defaultPrevented;
}

function type(target: HTMLElement, text: string) {
  for (const character of text) expect(input(target, "insertText", character)).toBe(true);
}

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

    for (const refused of ["insertParagraph", "insertLineBreak", "formatBold", "historyUndo", "insertFromDrop"]) {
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
    expect(input(paragraph, "insertText", "x")).toBe(true);
    await vi.waitFor(() => expect(edits()).toEqual([expect.objectContaining({ offset: 5, length: 0, replacement: "臺" })]));
    expect(paragraph.textContent).toBe("Hello臺");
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
