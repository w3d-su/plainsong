import { describe, expect, it } from "vitest";
import changelogEntry from "../../Fixtures/changelog-entry.mdx?raw";
import exportE0Markdown from "../../Fixtures/export-e0-markdown.md?raw";
import exportE0Mdx from "../../Fixtures/export-e0-mdx.mdx?raw";
import exportFHeavy from "../../Fixtures/export-f-heavy.md?raw";
import exportFMarkdown from "../../Fixtures/export-f-markdown.md?raw";
import exportFMdx from "../../Fixtures/export-f-mdx.mdx?raw";
import kitchenSink from "../../Fixtures/kitchen-sink.md?raw";
import kitchenSinkMdx from "../../Fixtures/kitchen-sink.mdx?raw";
import mathEdgeCases from "../../Fixtures/math-edge-cases.md?raw";
import mathFixture from "../../Fixtures/math.md?raw";
import meetingNotes from "../../Fixtures/meeting-notes.md?raw";
import perf100 from "../../Fixtures/perf-100kb.md?raw";
import productPage from "../../Fixtures/product-page.mdx?raw";
import releaseChecklist from "../../Fixtures/release-checklist.md?raw";
import large1mb from "../../Fixtures/large-1mb.md?raw";
import type { PreviewFileKind } from "../src/bridge";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import {
  type BlockKey,
  blockForKey,
  blockKey,
  candidateBlocks,
  domOwnText,
  editableBlockFor,
} from "../src/text-edit-dom";
import { type BlockTextModel, type TextEditPlan, modelForBlock, planTextEdit } from "../src/text-edit-plan";
import {
  type SourceRegion,
  collectRuns,
  documentScope,
  findSourceBlock,
  parseSource,
  scopeForBlock,
} from "../src/text-edit-source";

// docs/preview-text-editing-design.md, gate PT1. The oracle is the shipped pipeline: an
// accepted plan is rendered again from the edited document, the edited block must show
// exactly the planned text, and every other block must show what it did.

// The package has no Node types; the sweep and the timing read the environment.
declare const process: { env: Record<string, string | undefined> };

async function preview(kind: PreviewFileKind, source: string): Promise<HTMLElement> {
  const root = document.createElement("main");
  root.innerHTML = kind === "md" ? await renderMarkdown(source) : await renderMdx(source);
  return root;
}

function whole(source: string): SourceRegion {
  return { source, offset: 0, line: 1 };
}

interface Block {
  key: BlockKey;
  model: BlockTextModel;
}

/** The model of the first block that shows `text`, planned against its own scope. */
async function block(kind: PreviewFileKind, source: string, text: string): Promise<Block> {
  const root = await preview(kind, source);
  const element = candidateBlocks(root).find((candidate) => domOwnText(candidate) === text);
  expect(element, `no block shows ${JSON.stringify(text)}`).toBeDefined();
  const key = blockKey(root, element!)!;
  const scope = scopeForBlock(kind, whole(source), key);
  const model = scope && modelForBlock(scope, key, text);
  expect(model, `block ${JSON.stringify(text)} has no model`).toBeDefined();
  return { key, model: model! };
}

function applied(source: string, plan: Extract<TextEditPlan, { kind: "edit" }>): string {
  return source.slice(0, plan.offset) + plan.replacement + source.slice(plan.offset + plan.length);
}

/** Each editable block's own text, then the footnote definitions' text, which no edit may
 * change either. */
function ownTexts(root: Element): string[] {
  const footnotes = root.querySelector("section[data-footnotes]")?.textContent ?? "";
  return [...candidateBlocks(root).map((element) => `${element.tagName}:${domOwnText(element)}`), `footnotes:${footnotes}`];
}

/** Renders the edited document and fails unless only the edited block's text changed, to
 * the planned text. */
async function expectRendersAsPlanned(kind: PreviewFileKind, before: string, key: BlockKey, plan: TextEditPlan): Promise<void> {
  if (plan.kind !== "edit") throw new Error(`not an edit: ${JSON.stringify(plan)}`);
  const previous = await preview(kind, before);
  const next = await preview(kind, applied(before, plan));
  const edited = blockForKey(next, key)!;
  expect(domOwnText(edited)).toBe(plan.model.text);
  const expected = ownTexts(previous);
  expected[candidateBlocks(previous).indexOf(blockForKey(previous, key)!)] = `${edited.tagName}:${plan.model.text}`;
  expect(ownTexts(next)).toEqual(expected);
}

/** What a plan decides, without the model it carries. */
function decision(plan: TextEditPlan) {
  return plan.kind === "edit"
    ? { kind: plan.kind, offset: plan.offset, length: plan.length, replacement: plan.replacement, pending: plan.pending }
    : plan.kind === "pending" ? plan : { kind: plan.kind };
}

/** Fails unless planning against the whole document decides what `plan` did. */
function expectDocumentAgrees(kind: PreviewFileKind, source: string, block: Block, target: string, caret: number, plan: TextEditPlan, preferredRun?: number) {
  const reference = modelForBlock(documentScope(kind, source), block.key, block.model.text);
  expect(reference, "the document has a model where the scope has one").toBeDefined();
  expect(decision(planTextEdit(reference!, target, caret, preferredRun))).toEqual(decision(plan));
}

/** Plans the change in the block that shows `text`, and checks an edit against the
 * pipeline and against planning with the whole document. `source` is the edited document. */
async function edit(kind: PreviewFileKind, source: string, text: string, target: string, caret: number, preferredRun?: number) {
  const found = await block(kind, source, text);
  const plan = planTextEdit(found.model, target, caret, preferredRun);
  expectDocumentAgrees(kind, source, found, target, caret, plan, preferredRun);
  if (plan.kind !== "edit") return plan;
  await expectRendersAsPlanned(kind, source, found.key, plan);
  return { ...plan, source: applied(source, plan) };
}

describe("preview text edit planning", () => {
  it("inserts and deletes inside a paragraph", async () => {
    expect(await edit("md", "Hello world\n", "Hello world", "HelloX world", 6))
      .toMatchObject({ kind: "edit", offset: 5, length: 0, replacement: "X", source: "HelloX world\n" });
    expect(await edit("md", "Hello world\n", "Hello world", "Hell world", 4))
      .toMatchObject({ kind: "edit", offset: 4, length: 1, replacement: "", source: "Hell world\n" });
    expect(await edit("md", "Hello world\n", "Hello world", "Help world", 4))
      .toMatchObject({ kind: "edit", offset: 3, length: 2, replacement: "p" });
  });

  it("counts UTF-16 units before CJK and astral characters", async () => {
    const source = "---\ntitle: 標題\n---\n\n# 🎉 臺灣\n";
    expect(await edit("md", source, "🎉 臺灣", "🎉 臺北灣", 5))
      .toMatchObject({ kind: "edit", offset: source.indexOf("灣"), length: 0, replacement: "北" });
  });

  it("maps through escapes, emphasis, links and a soft-wrapped list item", async () => {
    expect(await edit("md", "a \\* b **c** [d](https://e.com) f\n", "a * b c d f", "a * b c dX f", 10, 2))
      .toMatchObject({ kind: "edit", source: "a \\* b **c** [dX](https://e.com) f\n" });
    expect(await edit("md", "a \\* b\n", "a * b", "a  b", 2))
      .toMatchObject({ kind: "edit", offset: 2, length: 2, source: "a  b\n" });
    expect(await edit("md", "- foo\n  bar\n", "foo\nbar", "foo\nXbar", 5))
      .toMatchObject({ kind: "edit", source: "- foo\n  Xbar\n" });
    expect(await edit("md", "> one\n> two\n", "one\ntwo", "one\ntwo!", 8))
      .toMatchObject({ kind: "edit", source: "> one\n> two!\n" });
  });

  it("chooses the run at a formatting boundary from the caret's text node", async () => {
    const source = "a **b** c\n";
    expect(await edit("md", source, "a b c", "a bX c", 4, 1)).toMatchObject({ kind: "edit", source: "a **bX** c\n" });
    expect(await edit("md", source, "a b c", "a bX c", 4, 2)).toMatchObject({ kind: "edit", source: "a **b**X c\n" });
    // Punctuation too. As typed, a `*` after `b` closes the bold and shows after it.
    expect(await edit("md", source, "a b c", "a b* c", 4, 1)).toMatchObject({ kind: "edit", source: "a **b\\*** c\n" });
    expect(await edit("md", source, "a b c", "a b* c", 4, 2)).toMatchObject({ kind: "edit", source: "a **b*** c\n" });
    // A `[` typed at the start of a link's text would start the text before the link.
    expect(await edit("md", "[d](https://e.com)\n", "d", "[d", 1, 0)).toMatchObject({ kind: "edit", source: "[\\[d](https://e.com)\n" });
  });

  it("escapes typed Markdown instead of changing the structure", async () => {
    expect(await edit("md", "a *b c\n", "a *b c", "a *b* c", 5)).toMatchObject({ kind: "edit", source: "a *b\\* c\n" });
    // A backslash does not escape inside a code span, so the earlier backtick is escaped.
    expect(await edit("md", "x `y z\n", "x `y z", "x `y` z", 5)).toMatchObject({ kind: "edit", source: "x \\`y\\` z\n" });
    expect(await edit("md", "| a | b |\n|---|---|\n| 1 | 2 |\n", "1", "1|", 2))
      .toMatchObject({ kind: "edit", source: "| a | b |\n|---|---|\n| 1\\| | 2 |\n" });
    // Nor inside inline math.
    expect(await edit("md", "cost $5 and 6\n", "cost $5 and 6", "cost $5 and $6", 13))
      .toMatchObject({ kind: "edit", source: "cost \\$5 and \\$6\n" });
    expect(await edit("md", "3\n", "3", "3.", 2)).toMatchObject({ kind: "edit", source: "3\\.\n" });
    expect(await edit("mdx", "a b\n", "a b", "a {b", 3)).toMatchObject({ kind: "edit", source: "a \\{b\n" });
    expect(await edit("mdx", "a b\n", "a b", "a <b", 3)).toMatchObject({ kind: "edit", source: "a \\<b\n" });
  });

  it("keeps whitespace Markdown would drop pending until the next character", async () => {
    const first = await block("md", "Hello\n", "Hello");
    expect(planTextEdit(first.model, "Hello ", 6)).toEqual({ kind: "pending", pending: 1 });
    const typed = planTextEdit(first.model, "Hello w", 7);
    expect(typed).toMatchObject({ kind: "edit", offset: 5, length: 0, replacement: " w", pending: 0 });
    await expectRendersAsPlanned("md", "Hello\n", first.key, typed);

    // Deleting the word leaves its space pending rather than in the source.
    expect(await edit("md", "Hello w\n", "Hello w", "Hello ", 6)).toMatchObject({ kind: "edit", source: "Hello\n", pending: 1 });
    // A space at the end of bold text would end the emphasis.
    const bold = await block("md", "**b**\n", "b");
    expect(planTextEdit(bold.model, "b ", 2)).toEqual({ kind: "pending", pending: 1 });
    expect(await edit("md", "**b**\n", "b", "b c", 3)).toMatchObject({ kind: "edit", source: "**b c**\n" });
    // `1.` would be a list item, so the period was escaped when it was typed.
    expect(await edit("md", "1\n", "1", "1.", 2)).toMatchObject({ kind: "edit", source: "1\\.\n" });
    const numbered = await block("md", "1\\.\n", "1.");
    expect(planTextEdit(numbered.model, "1. ", 3)).toEqual({ kind: "pending", pending: 1 });
    expect(await edit("md", "1\\.\n", "1.", "1. x", 4)).toMatchObject({ kind: "edit", source: "1\\. x\n" });
  });

  it("accepts typed text that Markdown links without changing what is shown", async () => {
    // remark-gfm links `www.e` whatever is escaped, so the typed text is taken as it is.
    expect(await edit("md", "see www.\n", "see www.", "see www.e", 9)).toMatchObject({ kind: "edit", source: "see www.e\n" });
    expect(await edit("md", "see www.e\n", "see www.e", "see www.ex", 10)).toMatchObject({ kind: "edit", source: "see www.ex\n" });
    expect(await edit("md", "mail a@b.\n", "mail a@b.", "mail a@b.c", 10)).toMatchObject({ kind: "edit", source: "mail a@b.c\n" });
  });

  it("refuses what it does not plan", async () => {
    // A line ending: Return is planned on its own.
    expect(await edit("md", "ab\n", "ab", "a\nb", 2)).toMatchObject({ kind: "rejected" });
    // All the text of a formatted span.
    expect(await edit("md", "a **b** c\n", "a b c", "a  c", 2)).toMatchObject({ kind: "rejected" });
    // A change across formatting.
    expect(await edit("md", "a **b** c\n", "a b c", "aX c", 2)).toMatchObject({ kind: "rejected" });
    // A run whose source is not its text.
    expect(await edit("md", "a &amp; b **c**\n", "a & b c", "a & bX c", 6, 0)).toMatchObject({ kind: "rejected" });
    expect(await edit("md", "a &amp; b **c**\n", "a & b c", "a & b cX", 8)).toMatchObject({ kind: "edit", source: "a &amp; b **cX**\n" });
    // Also when the reference ends the run and its first unit is the character it shows.
    expect((await block("md", "a &amp;\n", "a &")).model.runs[0].charStart).toBeUndefined();
    expect(await edit("md", "a &amp;\n", "a &", "a X&", 3)).toMatchObject({ kind: "rejected" });
  });

  it("leaves islands out of a block's own text", async () => {
    const root = await preview("md", "a `code` b $x$ c[^1] ![alt](i.png)\n\n[^1]: note\n");
    const paragraph = root.querySelector("p")!;
    expect(domOwnText(paragraph)).toBe("a  b  c ");
    expect(editableBlockFor(root, paragraph.querySelector("code")!.firstChild!)).toBeUndefined();
    expect(editableBlockFor(root, paragraph.firstChild!)).toBe(paragraph);
    expect(await edit("md", "a `code` b\n", "a  b", "a  bX", 5)).toMatchObject({ kind: "edit", source: "a `code` bX\n" });
  });

  it("leaves footnote definitions read-only, whatever blocks they hold", async () => {
    const source = "See [^1]\n\n[^1]: First\n\n    # Head\n\n    - item\n";
    const root = await preview("md", source);
    const section = root.querySelector("section[data-footnotes]")!;
    expect(section.querySelectorAll("p, h1, li").length).toBeGreaterThan(3);
    expect(candidateBlocks(root).map(domOwnText)).toEqual(["See "]);
    for (const element of Array.from(section.querySelectorAll("p, h1, li"))) {
      expect(editableBlockFor(root, element.firstChild!)).toBeUndefined();
    }
    const tree = parseSource("md", source);
    expect(findSourceBlock(tree, { tag: "p", line: 3, ordinal: 0 }, 1)).toBeUndefined();
    expect(findSourceBlock(tree, { tag: "h1", line: 5, ordinal: 0 }, 1)).toBeUndefined();
    // A footnote definition before the edited block in the source.
    expect(await edit("md", "[^1]: note\n\nSee[^1] here\n", "See here", "See here!", 9)).toMatchObject({ kind: "edit", offset: 24 });
  });
});


describe("preview text edit scope", () => {
  it("is the top-level block around the edited block, after the line ending before it", async () => {
    const source = "Intro\n\n  - one\n  - two **b**\n\nTail\n";
    const root = await preview("md", source);
    const item = candidateBlocks(root).find((element) => domOwnText(element) === "two b")!;
    const scope = scopeForBlock("md", whole(source), blockKey(root, item)!)!;
    // The list keeps the indentation of its first marker, or its second item would nest.
    expect(scope).toMatchObject({ source: "\n  - one\n  - two **b**", offset: 6, line: 2, definitions: "" });
    expect(await edit("md", source, "two b", "two bX", 6, 1)).toMatchObject({ source: "Intro\n\n  - one\n  - two **bX**\n\nTail\n" });
  });

  it("counts offsets and lines from the region's place in the document", async () => {
    const before = "# Title\n\nFirst 臺灣\n\n";
    const region: SourceRegion = { source: "Second\n\nThird *x*\n", offset: before.length, line: 5 };
    const document = before + region.source;
    const root = await preview("md", document);
    const key = blockKey(root, candidateBlocks(root).find((element) => domOwnText(element) === "Third x")!)!;
    expect(key.line).toBe(7);
    const scope = scopeForBlock("md", region, key)!;
    expect(scope).toMatchObject({ source: "\nThird *x*", offset: document.indexOf("Third") - 1, line: 6 });
    const plan = planTextEdit(modelForBlock(scope, key, "Third x")!, "Third x!", 8, 1);
    expect(plan).toMatchObject({ kind: "edit", offset: document.indexOf("x") + 1, length: 0, replacement: "!" });
    await expectRendersAsPlanned("md", document, key, plan);
  });

  it("carries the definitions that decide what a typed reference is", async () => {
    const source = [
      "[Ref]: https://e.com", "", "see [ref", "",
      // A definition in a block quote, over two lines, and one with an escaped bracket.
      "> [other]:", ">   /o", "", "and [other", "", "[a\\]b]: /ab", "", "or [a\\]b", "",
      "more[^n", "", "[^n]: A note", "    in two lines.", "",
    ].join("\n");
    const first = await block("md", source, "see [ref");
    expect(first.model.scope).toMatchObject({
      source: "\nsee [ref",
      definitions: "[ref]: x\n\n[other]: x\n\n[a\\]b]: x\n\n[^n]: x",
    });
    // With the definition, `[ref]` would be a link to it; without, it is text as typed.
    expect(await edit("md", source, "see [ref", "see [ref]", 9)).toMatchObject({ kind: "edit", replacement: "\\]" });
    expect(await edit("md", "see [ref\n", "see [ref", "see [ref]", 9)).toMatchObject({ kind: "edit", replacement: "]" });
    expect(await edit("md", source, "and [other", "and [other]", 11)).toMatchObject({ kind: "edit", replacement: "\\]" });
    expect(await edit("md", source, "or [a]b", "or [a]b]", 8)).toMatchObject({ kind: "edit", replacement: "\\]" });
    expect(await edit("md", source, "more[^n", "more[^n]", 8)).toMatchObject({ kind: "edit", replacement: "\\]" });
  });

  it("writes each definition so that it defines the same link identifier, once", async () => {
    // Normalizing trimmed the space before `^`, without which the label is a footnote's,
    // and the one after a backslash, without which the backslash escapes the bracket.
    const source = "[ ^a]: /u\n\n[b\\ ]: /u\n\n[c]: /u\n\n[C]: /v\n\nsee [ ^a and [b\\  x\n";
    const text = "see [ ^a and [b\\  x";
    expect((await block("md", source, text)).model.scope.definitions).toBe("[ ^a]: x\n\n[b\\ ]: x\n\n[c]: x");
    expect(await edit("md", source, text, "see [ ^a] and [b\\  x", 9)).toMatchObject({ kind: "edit", replacement: "\\]" });
    expect(await edit("md", source, text, "see [ ^a and [b\\ ] x", 18))
      .toMatchObject({ kind: "edit", replacement: expect.stringContaining("\\]") });
  });

  it("starts with the blocks before it back to a blank line", async () => {
    // The block's first line can change the block above it: it can become the title of a
    // definition without one, or the delimiter row of a table whose header is a definition.
    const source = '[ref]: https://e.com\n"title\n';
    expect((await block("md", source, '"title')).model.scope)
      .toMatchObject({ source: '[ref]: https://e.com\n"title', offset: 0, line: 1, definitions: "" });
    expect(await edit("md", source, '"title', '"title"', 7)).toMatchObject({ kind: "edit", replacement: '\\"' });
    expect(await edit("md", "[ref]:\n  /u\n(title\n", "(title", "(title)", 7)).toMatchObject({ kind: "edit", replacement: "\\)" });
    expect(await edit("md", "[ref]: /u\n'a\nb\n", "'a\nb", "'a\nb'", 5)).toMatchObject({ kind: "edit", replacement: "\\'" });
    expect(await edit("md", '[ref]: https://e.com\n"title"x\n', '"title"x', '"title"', 7)).toMatchObject({ kind: "rejected" });
    expect(await edit("md", '[ref]: https://e.com "Docs"\nx|-\n', "x|-", "|-", 0)).toMatchObject({ kind: "rejected" });
    expect(await edit("md", 'Intro\n\n[Ref]: /u "T"\n==\n---\n\nTail\n', "==", "==x", 3)).toMatchObject({ kind: "rejected" });
    // After indented code, `2)` does not start a list.
    expect(await edit("md", "    code\n2 two\n", "2 two", "2) two", 2)).toMatchObject({ kind: "edit" });
    expect(await edit("md", "    code\n2) two\n", "2) two", "2) two!", 6)).toMatchObject({ kind: "edit" });
  });

  it("takes in a fence with a blank line whole, so the scope parses as the document does", async () => {
    // A blank line inside the fence is not where the scope starts, and the definitions
    // appended after the scope cannot fall into the fence: it closes before them.
    const source = "Intro\n\n```\ncode\n\n```\nTail [x\n\n[x]: /u\n";
    expect((await block("md", source, "Tail [x")).model.scope)
      .toMatchObject({ source: "\n```\ncode\n\n```\nTail [x", definitions: "[x]: x" });
    expect(await edit("md", source, "Tail [x", "Tail [x]", 8)).toMatchObject({ kind: "edit", replacement: "\\]" });
    expect(await edit("md", "~~~\na\n\n~~~\nTail\n", "Tail", "Tail!", 5))
      .toMatchObject({ kind: "edit", source: "~~~\na\n\n~~~\nTail!\n" });
  });

  it("finds the block's lines with any line ending", async () => {
    // CR only, and the second of two paragraphs with the same text.
    const source = "Same\r\rSame\r";
    const root = await preview("md", source);
    const key = blockKey(root, candidateBlocks(root)[1])!;
    const scope = scopeForBlock("md", whole(source), key)!;
    expect(scope).toMatchObject({ source: "\rSame", offset: 5, line: 2 });
    const found = { key, model: modelForBlock(scope, key, "Same")! };
    const plan = planTextEdit(found.model, "Same!", 5);
    expect(plan).toMatchObject({ kind: "edit", offset: 10, length: 0, replacement: "!" });
    expectDocumentAgrees("md", source, found, "Same!", 5, plan);
    await expectRendersAsPlanned("md", source, key, plan);
    expect(await edit("md", "Intro\r\n\r\n- one\r\n- two\r\n", "two", "two!", 4)).toMatchObject({ kind: "edit", offset: 21 });
    // A soft line break shows as LF whatever it is in the source.
    expect(await edit("md", "foo\r\nbar\r\n", "foo\nbar", "foo\nbar!", 8)).toMatchObject({ kind: "edit", source: "foo\r\nbar!\r\n" });
    expect(await edit("md", "foo\rbar\r", "foo\nbar", "fooX\nbar", 4)).toMatchObject({ kind: "edit", source: "fooX\rbar\r" });
    expect(await edit("md", "foo\rbar\r", "foo\nbar", "foobar", 3)).toMatchObject({ kind: "edit", source: "foobar\r" });
    expect(await edit("md", "- foo\r\n  bar\r\n", "foo\nbar", "foo\nXbar", 5)).toMatchObject({ kind: "edit", source: "- foo\r\n  Xbar\r\n" });
    expect(await edit("md", "> one \r\n> two\r\n", "one\ntwo", "one\n2two", 5)).toMatchObject({ kind: "edit", source: "> one \r\n> 2two\r\n" });
  });

  it("takes the MDX block on its first line, and none after its last", async () => {
    const source = "<A>\n\none\n\n</A><B>\n\ntwo\n\n</B>\n";
    expect((await block("mdx", source, "one")).model.scope).toMatchObject({ source: "<A>\n\none\n\n</A>", offset: 0, line: 1 });
    expect((await block("mdx", source, "two")).model.scope).toMatchObject({ source: source.slice(0, -1), offset: 0, line: 1 });
    expect(await edit("mdx", source, "one", "one!", 4)).toMatchObject({ kind: "edit", source: "<A>\n\none!\n\n</A><B>\n\ntwo\n\n</B>\n" });
    expect(await edit("mdx", source, "two", "two!", 4)).toMatchObject({ kind: "edit", source: "<A>\n\none\n\n</A><B>\n\ntwo!\n\n</B>\n" });
  });

  it("keeps a U+FEFF that starts a line or that an edit brings there, and counts past one that starts the document", async () => {
    // micromark drops U+FEFF at the start of its input and counts offsets from after it.
    const inside = "First\n\n\uFEFFSecond\n";
    expect((await block("md", inside, "\uFEFFSecond")).model.scope).toMatchObject({ source: "\n\uFEFFSecond", offset: 6, line: 2 });
    expect(await edit("md", inside, "\uFEFFSecond", "\uFEFFSecond!", 8)).toMatchObject({ kind: "edit", offset: 14 });
    const leading = "\uFEFFFirst\n\nSecond\n";
    expect(await edit("md", leading, "First", "First!", 6)).toMatchObject({ kind: "edit", offset: 6 });
    expect(await edit("md", leading, "Second", "Second!", 7)).toMatchObject({ kind: "edit", offset: 14 });
    expect(await edit("md", leading, "First", "\uFEFFFirst", 1)).toMatchObject({ kind: "edit", offset: 1 });
    expect(await edit("md", "x\n\nabc\n", "abc", "\uFEFFabc", 1)).toMatchObject({ kind: "edit", offset: 3 });
    expect(await edit("md", "x\n\na\uFEFFb\n", "a\uFEFFb", "\uFEFFb", 0)).toMatchObject({ kind: "edit", offset: 3, length: 1 });
    expect(await edit("md", "\uFEFF\uFEFFtext\n", "\uFEFFtext", "\uFEFFtext!", 6)).toMatchObject({ kind: "edit", offset: 6 });
  });

  it("has no model for a block that shows a reference", async () => {
    const source = "[ref]: https://e.com\n\nsee [ref] now\n";
    const root = await preview("md", source);
    const paragraph = root.querySelector("p")!;
    expect(domOwnText(paragraph)).toBe("see ref now");
    const key = blockKey(root, paragraph)!;
    expect(modelForBlock(scopeForBlock("md", whole(source), key)!, key, "see ref now")).toBeUndefined();
  });

  it("is undefined for a block the region does not have", () => {
    expect(scopeForBlock("md", whole("text\n"), { tag: "p", line: 3, ordinal: 0 })).toBeUndefined();
    expect(scopeForBlock("mdx", whole("a {\n"), { tag: "p", line: 1, ordinal: 0 })).toBeUndefined();
  });
});

const fixtures: Record<string, string> = {
  "changelog-entry.mdx": changelogEntry,
  "export-e0-markdown.md": exportE0Markdown,
  "export-e0-mdx.mdx": exportE0Mdx,
  "export-f-heavy.md": exportFHeavy,
  "export-f-markdown.md": exportFMarkdown,
  "export-f-mdx.mdx": exportFMdx,
  "kitchen-sink.md": kitchenSink,
  "kitchen-sink.mdx": kitchenSinkMdx,
  "math-edge-cases.md": mathEdgeCases,
  "math.md": mathFixture,
  "meeting-notes.md": meetingNotes,
  "perf-100kb.md": perf100,
  "product-page.mdx": productPage,
  "release-checklist.md": releaseChecklist,
};

function fixture(name: string): { kind: PreviewFileKind; source: string } {
  return { kind: name.endsWith(".mdx") ? "mdx" : "md", source: fixtures[name] };
}

async function modelledBlocks(kind: PreviewFileKind, source: string) {
  const root = await preview(kind, source);
  const elements = candidateBlocks(root).filter((element) => domOwnText(element) !== "");
  const tree = parseSource(kind, source);
  const models = elements.map((element) => {
    const key = blockKey(root, element)!;
    const scope = scopeForBlock(kind, whole(source), key, tree);
    return { key, model: scope && modelForBlock(scope, key, domOwnText(element)) };
  });
  return { elements, models };
}

describe("preview text edit planning: fixtures", () => {
  // Blocks with text of their own (paragraphs, headings, list items, table cells) that get
  // a model, and the characters of that text that map to a source range. Code, math and
  // MDX placeholders are not a block's own text.
  it("reports how much fixture text maps to source", async () => {
    const rows: Record<string, string> = {};
    for (const name of Object.keys(fixtures)) {
      const { kind, source } = fixture(name);
      const { elements, models } = await modelledBlocks(kind, source);
      let ownCharacters = 0;
      let editableCharacters = 0;
      let modelled = 0;
      for (const [index, element] of elements.entries()) {
        ownCharacters += domOwnText(element).length;
        const model = models[index].model;
        if (!model) continue;
        modelled += 1;
        for (const run of model.runs) if (run.charStart) editableCharacters += run.textEnd - run.textStart;
      }
      rows[name] = `blocks ${modelled}/${elements.length}, characters ${editableCharacters}/${ownCharacters}`;
    }
    expect(rows).toMatchSnapshot();
  }, 120_000);

  // PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES=<n> PLAINSONG_TEXT_EDIT_SWEEP_REPORT=<file> runs a
  // larger sample and writes its counts, rejections and unmodelled blocks to the file.
  it("renders every accepted random edit as planned, and plans it as the whole document does", async () => {
    const sweep = process.env.PLAINSONG_TEXT_EDIT_SWEEP_REPORT;
    const samples = sweep ? Number(process.env.PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES ?? 60) : 6;
    const insertions = ["x", "臺", "*", "_", "`", "[", "]", "<", "$", "|", "{", "&", "#", " ", "~", "!", "\\"];
    const totals: Record<string, string> = {};
    const notes: string[] = [];
    for (const name of Object.keys(fixtures).filter((candidate) => candidate !== "perf-100kb.md" && candidate !== "export-f-heavy.md")) {
      const { kind, source } = fixture(name);
      const { elements, models } = await modelledBlocks(kind, source);
      for (const [index, entry] of models.entries()) {
        if (!entry.model) notes.push(`${name}: no model for <${elements[index].tagName.toLowerCase()}> ${JSON.stringify(domOwnText(elements[index]))}`);
      }
      const usable = models.filter((entry): entry is Block => entry.model !== undefined);
      const random = generator(name.length * 7919);
      const counts = { edit: 0, pending: 0, rejected: 0 };
      for (let sample = 0; sample < samples && usable.length > 0; sample++) {
        const found = usable[Math.floor(random() * usable.length)];
        const { key, model } = found;
        const offset = Math.floor(random() * (model.text.length + 1));
        const targets = insertions.map((inserted) => ({
          target: model.text.slice(0, offset) + inserted + model.text.slice(offset),
          caret: offset + inserted.length,
        }));
        if (offset < model.text.length) targets.push({ target: model.text.slice(0, offset) + model.text.slice(offset + 1), caret: offset });
        for (const { target, caret } of targets) {
          const plan = planTextEdit(model, target, caret);
          counts[plan.kind] += 1;
          expectDocumentAgrees(kind, source, found, target, caret, plan);
          if (plan.kind === "edit") await expectRendersAsPlanned(kind, source, key, plan);
          if (plan.kind === "rejected") notes.push(`${name}: rejected ${JSON.stringify(model.text)} -> ${JSON.stringify(target)}`);
        }
      }
      totals[name] = `edit ${counts.edit}, pending ${counts.pending}, rejected ${counts.rejected}`;
    }
    if (sweep) {
      const { writeFileSync } = (await import("node:fs" as string)) as { writeFileSync(path: string, data: string): void };
      writeFileSync(sweep, `${JSON.stringify({ samples, totals, notes }, null, 2)}\n`);
    } else {
      expect(totals).toMatchSnapshot();
    }
  }, 900_000);

  // PT1: planning one typed character takes under 2 ms in the 1 MiB fixture. The region is
  // one section of it, as a segment of the rendered document is. The time is a JSDOM
  // number on whatever else the machine is doing, so it fails the test only off CI, as the
  // Swift budgets do.
  it("plans a typed character in the 1 MiB fixture within the budget", () => {
    const start = large1mb.indexOf("## Section 00400\n");
    const end = large1mb.indexOf("## Section 00401\n");
    expect(start).toBeGreaterThan(300_000);
    const region: SourceRegion = {
      source: large1mb.slice(start, end),
      offset: start,
      line: large1mb.slice(0, start).split("\n").length,
    };
    const tree = parseSource("md", region.source);
    const paragraph = (tree.children ?? []).find((node) => node.type === "paragraph")!;
    const key: BlockKey = { tag: "p", line: region.line + paragraph.position!.start.line - 1, ordinal: 0 };
    let text = "";
    collectRuns(paragraph, (node) => {
      text += node.value ?? "";
    });
    let model = modelForBlock(scopeForBlock("md", region, key, tree)!, key, text)!;
    expect(model.text.length).toBeGreaterThan(80);

    let document = large1mb;
    const durations: number[] = [];
    for (let typed = 0; typed < 40; typed++) {
      const offset = 20 + typed;
      const started = performance.now();
      const plan = planTextEdit(model, `${model.text.slice(0, offset)}x${model.text.slice(offset)}`, offset + 1);
      durations.push(performance.now() - started);
      if (plan.kind !== "edit") throw new Error(`not an edit: ${JSON.stringify(plan)}`);
      document = applied(document, plan);
      model = plan.model;
    }
    // The edits are ranges of the document, not of the region.
    expect(document.length).toBe(large1mb.length + 40);
    expect(document.slice(model.scope.offset, model.scope.offset + model.scope.source.length)).toBe(model.scope.source);
    // The first plans warm the parser.
    const settled = durations.slice(10).sort((left, right) => left - right);
    const median = settled[Math.floor(settled.length / 2)];
    const quartile = settled[Math.floor(settled.length / 4)];
    console.log(`TEXT EDIT PLAN large-1mb.md median ${median.toFixed(3)} ms, lower quartile ${quartile.toFixed(3)} ms, slowest ${settled[settled.length - 1].toFixed(3)} ms`);
    // The lower quartile: a busy machine slows most samples, and parsing the document
    // instead of the block would slow every one a hundredfold.
    if (!process.env.CI) expect(quartile).toBeLessThan(2);
  });
});

/** mulberry32: the samples are the same on every run. */
function generator(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let value = state;
    value = Math.imul(value ^ (value >>> 15), value | 1);
    value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
    return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
  };
}
