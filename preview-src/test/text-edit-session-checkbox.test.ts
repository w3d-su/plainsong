import { describe, expect, it } from "vitest";
import {
  applied, block, caret, editing, messages, press, render, type, usePreviewPage,
} from "./text-edit-session-page";

// A click on a checkbox reports the toggle and leaves the box as rendered. Only a render of
// the accepted source changes it, also while the item it belongs to is being edited.
describe("a checkbox in the item being edited", () => {
  usePreviewPage();

  const box = () => document.querySelector<HTMLInputElement>("#preview-root input[data-task-checkbox]")!;
  const toggles = () => messages.flatMap((message) => (message.name === "checkboxToggled" ? [message.payload] : []));

  async function editTask(): Promise<string> {
    await render(1, "- [ ] task\n");
    const item = block("li");
    press(item);
    const text = Array.from(item.childNodes).find((node) => node.textContent?.includes("task"))!;
    caret(text, text.textContent!.length);
    type(item, "s");
    return applied("- [ ] task\n");
  }

  it("changes with the render of the accepted toggle, which ends the session", async () => {
    const source = await editTask();
    expect(source).toBe("- [ ] tasks\n");
    await render(2, source, { textEdit: { renderID: 1, sequence: 1 } });
    expect(editing()).toBe(block("li"));

    box().click();
    expect(toggles()).toEqual([{ renderID: 2, version: 2, line: 1, checked: true }]);
    expect(box().checked).toBe(false);

    await render(3, "- [x] tasks\n");
    expect(box().checked).toBe(true);
    expect(block("li").textContent?.trim()).toBe("tasks");
    expect(editing()).toBeNull();
  });

  it("keeps the rendered state and the typed text when the toggle is refused", async () => {
    const source = await editTask();
    box().click();
    // The click names the render before the typing, so the editor refuses it.
    expect(toggles()).toEqual([{ renderID: 1, version: 1, line: 1, checked: true }]);
    expect(box().checked).toBe(false);

    await render(2, source, { textEdit: { renderID: 1, sequence: 1 } });
    expect(box().checked).toBe(false);
    expect(editing()).toBe(block("li"));
    expect(block("li").textContent?.trim()).toBe("tasks");
  });
});
