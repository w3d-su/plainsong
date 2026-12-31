import { describe, expect, it } from "vitest";
import {
  applied, block, caret, edits, editing, input, key, messages, press, render, type, usePreviewPage,
} from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.6: a bare URL or e-mail address is its own link
// target. The patch skips the edited block, so its links must take the render's targets, or
// a click opens the address the text had before the edit.

usePreviewPage();

/** What a click on the link `index` opens, or undefined when it opens nothing. */
function opened(index = 0): string | undefined {
  const from = messages.length;
  document.querySelectorAll("#preview-root a")[index].dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
  return messages.slice(from).flatMap((message) => (message.name === "linkClicked" ? [message.payload.href] : []))[0];
}

/** Types `text` in the link `index`, at `offset` of its text. */
function typeIn(index: number, offset: number, text: string) {
  caret(document.querySelectorAll("#preview-root a")[index].firstChild!, offset);
  type(editing(), text);
}

/** The render of the edits sent since render 1. */
const renderEdits = (renderID: number, source: string) =>
  render(renderID, applied(source), { textEdit: { renderID: 1, sequence: edits().length } });

describe("preview text edit session: links", () => {
  it.each([
    ["See https://example.com/a now\n", 21, "z", "https://example.com/az"],
    ["See www.example.com/a now\n", 4, "x", "http://www.xexample.com/a"],
    ["Write to bob@example.com now\n", 0, "a", "mailto:abob@example.com"],
  ])("opens the address it shows after an edit: %j", async (source, offset, text, expected) => {
    await render(1, source);
    press(block("p"));
    typeIn(0, offset, text);
    await renderEdits(2, source);
    expect(opened()).toBe(expected);
    // No render follows the end of the session.
    key(editing(), "Escape");
    expect(opened()).toBe(expected);
  });

  it("opens nothing while the text is no address, and opens again when it is one", async () => {
    const source = "See https://example.com now\n";
    await render(1, source);
    press(block("p"));
    const text = block("a").firstChild!;
    caret(text, 1);
    input(editing(), "deleteContentBackward", null, [text, 0, text, 1]);
    expect(applied(source)).toBe("See ttps://example.com now\n");
    await renderEdits(2, source);
    expect(opened()).toBeUndefined();
    typeIn(0, 0, "h");
    expect(applied(source)).toBe(source);
    await renderEdits(3, source);
    expect(opened()).toBe("https://example.com");
  });

  it("finds each link by its place, beside an address typed there and a space only the page has", async () => {
    const source = "www.a.com and [b](https://b.com) or [b](https://c.com)\n";
    await render(1, source);
    press(block("p"));
    const last = block("p").lastChild!.previousSibling!.firstChild!;
    // The page has no link for the address typed at the end until the block is rendered anew.
    caret(last, 1);
    type(editing(), " www.d.com");
    typeIn(0, 9, "x");
    caret(block("a").firstChild!, 0);
    type(editing(), " ");
    expect(applied(source)).toContain("www.a.comx and [b](https://b.com) or [b](https://c.com");
    await renderEdits(2, source);
    expect([opened(0), opened(1), opened(2)]).toEqual(["http://www.a.comx", "https://b.com", "https://c.com"]);
  });

  it("takes the target of a render that came during a composition that wrote nothing", async () => {
    const source = "See https://example.com now\n";
    await render(1, source);
    press(block("p"));
    typeIn(0, 19, "/a");
    const text = block("a").firstChild as Text;
    block("p").dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
    text.insertData(8, "ㄊ");
    caret(text, 9);
    await renderEdits(2, source);
    text.deleteData(8, 1);
    caret(text, 8);
    block("p").dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(edits()).toHaveLength(2);
    expect(block("a").textContent).toBe("https://example.com/a");
    expect(opened()).toBe("https://example.com/a");
  });

  it("updates a nested item edited just before the item around it", async () => {
    const source = "- parent\n  - https://example.com now\n";
    await render(1, source);
    press(block("li li"));
    typeIn(0, 19, "/a");
    press(block("li"));
    expect(editing()).toBe(block("li"));
    await renderEdits(2, source);
    expect(editing()).toBe(block("li"));
    expect(opened()).toBe("https://example.com/a");
  });
});
