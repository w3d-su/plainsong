import { beforeEach, expect, vi } from "vitest";
import type { BridgeMessage, RenderPayload, TextEditedPayload } from "../src/bridge";

// The page the tests of the editing session type into (docs/preview-text-editing-design.md
// §2.2, §2.5, §2.6). JSDOM has no editing of its own, so the events are the ones WebKit
// sends; PreviewKit's hosted tests type into the real page.

export const messages: BridgeMessage[] = [];

/** Loads the page afresh before each test. */
export function usePreviewPage(): void {
  beforeEach(async () => {
    vi.resetModules();
    messages.length = 0;
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = { messageHandlers: { bridge: {
      postMessage: (message: BridgeMessage) => messages.push(message),
    } } };
    await import("../src/index");
  });
}

export async function render(renderID: number, text: string, options: Partial<RenderPayload> = {}) {
  const payload: RenderPayload = {
    renderID, version: renderID, text, fileKind: "md", baseDir: null, assetRootID: "test-root",
    theme: "light", allowRemoteImages: false, lineBreaks: "standard", textEditing: true, ...options,
  };
  window.PlainsongBridge.receive({ name: "render", payload });
  await vi.waitFor(() => expect(messages.some((message) =>
    message.name === "renderComplete" && message.payload.renderID === renderID)).toBe(true));
}

export function edits(): TextEditedPayload[] {
  return messages.flatMap((message) => (message.name === "textEdited" ? [message.payload] : []));
}

export function block(selector: string): HTMLElement {
  return document.querySelector<HTMLElement>(`#preview-root ${selector}`)!;
}

/** Presses the pointer on `element`, as a click in its text does before the caret moves. */
export function press(element: Element) {
  element.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
}

export function caret(node: Node, offset: number) {
  document.getSelection()!.collapse(node, offset);
}

export function caretPlace(): { text: string | null; offset: number } {
  const selection = document.getSelection()!;
  return { text: selection.focusNode!.textContent, offset: selection.focusOffset };
}

/** The `beforeinput` WebKit sends. `range` is the target range WebKit names. */
export function input(target: Element, inputType: string, data: string | null = null, range?: [Node, number, Node, number]): boolean {
  const event = new InputEvent("beforeinput", { bubbles: true, cancelable: true, inputType, data });
  if (range) {
    const [startContainer, startOffset, endContainer, endOffset] = range;
    Object.defineProperty(event, "getTargetRanges", {
      value: () => [{ startContainer, startOffset, endContainer, endOffset, collapsed: startContainer === endContainer && startOffset === endOffset }],
    });
  }
  target.dispatchEvent(event);
  return event.defaultPrevented;
}

export function type(target: HTMLElement, text: string) {
  for (const character of text) expect(input(target, "insertText", character)).toBe(true);
}

/** A composition: WebKit writes the marked text itself, and its input events cannot be
 * cancelled. `commit` leaves the committed text in the DOM. */
export function compose(target: Element, commit: () => void) {
  target.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
  commit();
  expect(input(target, "insertCompositionText", "x")).toBe(false);
  target.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
}

export function key(target: Element, name: string, init: KeyboardEventInit = {}): boolean {
  const event = new KeyboardEvent("keydown", { key: name, bubbles: true, cancelable: true, ...init });
  target.dispatchEvent(event);
  return event.defaultPrevented;
}

/** The block being edited. */
export function editing(): HTMLElement {
  return document.querySelector<HTMLElement>("#preview-root [contenteditable]")!;
}

/** `text` with the edits sent, as Swift applies them. */
export function applied(text: string): string {
  return edits().reduce((source, edit) => {
    expect(source.slice(edit.offset, edit.offset + edit.length)).toBe(edit.expected);
    return source.slice(0, edit.offset) + edit.replacement + source.slice(edit.offset + edit.length);
  }, text);
}

export function texts(selector: string): string[] {
  return Array.from(document.querySelectorAll(`#preview-root ${selector}`), (element) => element.textContent?.trim() ?? "");
}

export const pageOnly = "[data-text-edit-page-only]";
