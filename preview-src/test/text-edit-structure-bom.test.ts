import { describe, expect, it } from "vitest";
import type { PreviewFileKind } from "../src/bridge";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import { beforeBlanks, linePrefix } from "../src/text-edit-blocks";
import { blockKey, candidateBlocks, domOwnText } from "../src/text-edit-dom";
import { modelForBlock } from "../src/text-edit-plan";
import { scopeForBlock } from "../src/text-edit-source";
import { type StructurePlan, planBreak, planDrop, planFill, planJoin, planRemove, planReturn } from "../src/text-edit-structure";
import { applied, block, caret, edits, key, press, render, texts, type, usePreviewPage } from "./text-edit-session-page";

// docs/preview-text-editing-design.md §2.10 in a document that starts with U+FEFF, which the
// parser drops and does not count. Every plan must be the one of the document without it,
// one unit further on.

const bom = "\uFEFF";

/** What `plan` does to `source`, and the caret's block after it. */
function outcome(source: string, plan: StructurePlan): unknown {
  switch (plan.kind) {
    case "rejected": return plan.reason;
    case "pending": return { side: plan.side, written: outcome(source, planFill(plan.block, "x")), leaving: plan.block.leaving && outcome(source, planFill(plan.block.leaving, "x")) };
    default: {
      const edited = source.slice(0, plan.offset) + plan.replacement + source.slice(plan.offset + plan.length);
      const after = plan.kind === "edit" ? { text: plan.model.text, key: plan.model.key, caret: plan.caret, stays: plan.stays }
        : plan.kind === "removed" ? { written: outcome(edited, planFill(plan.block, "x")), dropped: outcome(edited, planDrop(plan.block)) }
        : {};
      return { edited: edited.replace(bom, ""), length: plan.length, replacement: plan.replacement, ...after };
    }
  }
}

/** Every plan for every caret of every block of the document. */
async function plans(kind: PreviewFileKind, source: string): Promise<unknown[]> {
  const root = document.createElement("main");
  root.innerHTML = kind === "md" ? await renderMarkdown(source) : await renderMdx(source);
  const found: unknown[] = [];
  for (const element of candidateBlocks(root)) {
    const blockAt = blockKey(root, element)!;
    const text = domOwnText(element);
    const region = { source, offset: 0, line: 1 };
    const scope = scopeForBlock(kind, region, blockAt);
    const model = scope && modelForBlock(scope, blockAt, text);
    if (text === "" || !model) continue;
    for (let at = 0; at <= text.length; at++) {
      found.push([text, at, outcome(source, planReturn(model, at)), outcome(source, planBreak(model, at, undefined, at === text.length ? "x" : ""))]);
    }
    const wide = scopeForBlock(kind, region, blockAt, undefined, 1)!;
    found.push([text, outcome(source, planJoin(wide, blockAt)), outcome(source, planRemove(wide, blockAt, text))]);
  }
  return found;
}

describe("preview text edit structure plans after a U+FEFF", () => {
  it.each<[PreviewFileKind, string]>([
    ["md", "Hello\n"],
    ["md", "Hello **bold** end\n\nWorld\n"],
    ["md", "one\ntwo\n\nthree\n"],
    ["md", "# Head\n\nBody\n"],
    ["md", "# Head\nBody\n"],
    ["md", "- one\n- two\n\nTail\n"],
    ["md", "- one\n\n- two\n"],
    ["md", "8. one\n9. two\n10. three\n"],
    ["md", "- [x] done\n- [ ] open\n"],
    ["md", "> quote\n>\n> more\n\nTail\n"],
    ["md", "> only\n"],
    ["md", "  - in\n  - dented\n"],
    ["md", "---\ntitle: a\n---\n\nBody\n"],
    ["md", "Hello\r\n\r\nWorld\r\n"],
    ["mdx", "Hello {1}\n\n<Note>\n\nInside\n\n</Note>\n"],
  ])("are those of the document without it: %s %j", async (kind, source) => {
    const expected = await plans(kind, source);
    expect(expected.length).toBeGreaterThan(0);
    expect(await plans(kind, bom + source)).toEqual(expected);
  });

  it("count the first line from after it", () => {
    expect(linePrefix(`${bom}> a`, 3)).toBe("> ");
    expect(beforeBlanks("> a", 2)).toBe(1);
    expect(beforeBlanks(`${bom}> a`, 3)).toBe(2);
  });
});

describe("preview text edit structure keys after a U+FEFF", () => {
  usePreviewPage();

  it("starts a paragraph with Return at the end, and splits one", async () => {
    const source = `${bom}Hello\n`;
    await render(1, source);
    press(block("p"));
    caret(block("p").firstChild!, 5);
    key(block("p"), "Enter");
    type(document.querySelector<HTMLElement>("#preview-root [contenteditable]")!, "x");
    expect(applied(source)).toBe(`${bom}Hello\n\nx\n`);

    press(block("p"));
    caret(block("p").firstChild!, 2);
    key(block("p"), "Enter");
    expect(applied(source)).toBe(`${bom}He\n\nllo\n\nx\n`);
    expect(texts("p")).toEqual(["He", "llo", "x"]);
  });

  it("joins the second paragraph to the first with Backspace at its start", async () => {
    const source = `${bom}Hello\n\nWorld\n`;
    await render(1, source);
    const second = document.querySelectorAll<HTMLElement>("#preview-root p")[1];
    press(second);
    caret(second.firstChild!, 0);
    expect(key(second, "Backspace")).toBe(true);
    expect(applied(source)).toBe(`${bom}HelloWorld\n`);
    expect(texts("p")).toEqual(["HelloWorld"]);
  });

  it("writes a paragraph before the first one, and edits that one before the render", async () => {
    const source = `${bom}Hello\n`;
    await render(1, source);
    const paragraph = block("p");
    press(paragraph);
    caret(paragraph.firstChild!, 0);
    key(paragraph, "Enter");
    press(paragraph.previousElementSibling!);
    type(document.querySelector<HTMLElement>("#preview-root [contenteditable]")!, "x");
    press(paragraph);
    caret(paragraph.firstChild!, 5);
    type(paragraph, "!");
    expect(applied(source)).toBe(`${bom}x\n\nHello!\n`);
    expect(edits()).toHaveLength(2);
  });
});
