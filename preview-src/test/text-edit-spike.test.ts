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
import type { PreviewFileKind } from "../src/bridge";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import { type BlockTextModel, type TextEditPlan, modelForBlock, parseSource, planTextEdit } from "../src/text-edit-spike";
import {
  type BlockKey,
  blockForKey,
  blockKey,
  candidateBlocks,
  domOwnText,
  editableBlockFor,
} from "../src/text-edit-spike-dom";

// SPIKE evidence for docs/preview-text-editing-design.md (Spike C). The oracle is the real
// pipeline: an accepted plan is rendered again and must show exactly the planned text.

// The package has no Node types; only the sweep below reads the environment.
declare const process: { env: Record<string, string | undefined> };

async function preview(kind: PreviewFileKind, source: string): Promise<HTMLElement> {
  const root = document.createElement("main");
  root.innerHTML = kind === "md" ? await renderMarkdown(source) : await renderMdx(source);
  return root;
}

interface Block {
  key: BlockKey;
  model: BlockTextModel;
}

/** The model of the `index`-th block that shows `text`. */
async function block(kind: PreviewFileKind, source: string, text: string, index = 0): Promise<Block> {
  const root = await preview(kind, source);
  const element = candidateBlocks(root).filter((candidate) => domOwnText(candidate) === text)[index];
  expect(element, `no block shows ${JSON.stringify(text)}`).toBeDefined();
  const key = blockKey(root, element)!;
  const model = modelForBlock(kind, source, key, text);
  expect(model, `block ${JSON.stringify(text)} has no model`).toBeDefined();
  return { key, model: model! };
}

function ownTexts(root: Element): string[] {
  return candidateBlocks(root).map((element) => `${element.tagName}:${domOwnText(element)}`);
}

/** Renders the planned source and fails unless only the edited block's text changed, to
 * the planned text. */
async function expectRendersAsPlanned(kind: PreviewFileKind, before: string, key: BlockKey, plan: TextEditPlan): Promise<void> {
  if (plan.kind !== "edit") throw new Error(`not an edit: ${JSON.stringify(plan)}`);
  expect(plan.source).toBe(before.slice(0, plan.offset) + plan.replacement + before.slice(plan.offset + plan.length));
  const previous = await preview(kind, before);
  const next = await preview(kind, plan.source);
  const edited = blockForKey(next, key)!;
  expect(domOwnText(edited)).toBe(plan.model.text);
  const expected = ownTexts(previous);
  expected[candidateBlocks(previous).indexOf(blockForKey(previous, key)!)] = `${edited.tagName}:${plan.model.text}`;
  expect(ownTexts(next)).toEqual(expected);
}

async function edit(kind: PreviewFileKind, source: string, text: string, target: string, caret: number, preferredRun?: number) {
  const { key, model } = await block(kind, source, text);
  const plan = planTextEdit(model, target, caret, preferredRun);
  if (plan.kind === "edit") await expectRendersAsPlanned(kind, source, key, plan);
  return plan;
}

describe("preview text edit spike: source mapping", () => {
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
    expect(typed).toMatchObject({ kind: "edit", source: "Hello w\n", pending: 0 });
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

  it("refuses what the first version does not edit", async () => {
    // A line ending.
    expect(await edit("md", "ab\n", "ab", "a\nb", 2)).toMatchObject({ kind: "rejected" });
    // The last character of a run.
    expect(await edit("md", "a **b** c\n", "a b c", "a  c", 2)).toMatchObject({ kind: "rejected" });
    // A change across formatting.
    expect(await edit("md", "a **b** c\n", "a b c", "aX c", 2)).toMatchObject({ kind: "rejected" });
    // A run whose source is not its text.
    expect(await edit("md", "a &amp; b **c**\n", "a & b c", "a & bX c", 6, 0)).toMatchObject({ kind: "rejected" });
    expect(await edit("md", "a &amp; b **c**\n", "a & b c", "a & b cX", 8)).toMatchObject({ kind: "edit", source: "a &amp; b **cX**\n" });
  });

  it("leaves islands out of a block's own text", async () => {
    const root = await preview("md", "a `code` b $x$ c[^1] ![alt](i.png)\n\n[^1]: note\n");
    const paragraph = root.querySelector("p")!;
    expect(domOwnText(paragraph)).toBe("a  b  c ");
    expect(editableBlockFor(root, paragraph.querySelector("code")!.firstChild!)).toBeUndefined();
    expect(editableBlockFor(root, paragraph.firstChild!)).toBe(paragraph);
    expect(await edit("md", "a `code` b\n", "a  b", "a  bX", 5)).toMatchObject({ kind: "edit", source: "a `code` bX\n" });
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
    return { key, model: modelForBlock(kind, source, key, domOwnText(element), tree) };
  });
  return { root, elements, models };
}

describe("preview text edit spike: fixtures", () => {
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

  // PLAINSONG_TEXT_EDIT_SPIKE_SAMPLES=<n> PLAINSONG_TEXT_EDIT_SPIKE_REPORT=<file> runs a
  // larger sample and writes its counts, rejections and unmodelled blocks to the file.
  it("renders every accepted random edit as planned", async () => {
    const sweep = process.env.PLAINSONG_TEXT_EDIT_SPIKE_REPORT;
    const samples = sweep ? Number(process.env.PLAINSONG_TEXT_EDIT_SPIKE_SAMPLES ?? 60) : 6;
    const insertions = ["x", "臺", "*", "_", "`", "[", "]", "<", "$", "|", "{", "&", "#", " ", "~", "!", "\\"];
    const totals: Record<string, string> = {};
    const notes: string[] = [];
    for (const name of Object.keys(fixtures).filter((candidate) => candidate !== "perf-100kb.md" && candidate !== "export-f-heavy.md")) {
      const { kind, source } = fixture(name);
      const { elements, models } = await modelledBlocks(kind, source);
      for (const [index, entry] of models.entries()) {
        if (!entry.model) notes.push(`${name}: no model for <${elements[index].tagName.toLowerCase()}> ${JSON.stringify(domOwnText(elements[index]))}`);
      }
      const usable = models.filter((entry): entry is { key: BlockKey; model: BlockTextModel } => entry.model !== undefined);
      const random = generator(name.length * 7919);
      const counts = { edit: 0, pending: 0, rejected: 0 };
      for (let sample = 0; sample < samples && usable.length > 0; sample++) {
        const { key, model } = usable[Math.floor(random() * usable.length)];
        const offset = Math.floor(random() * (model.text.length + 1));
        const targets = insertions.map((inserted) => ({
          target: model.text.slice(0, offset) + inserted + model.text.slice(offset),
          caret: offset + inserted.length,
        }));
        if (offset < model.text.length) targets.push({ target: model.text.slice(0, offset) + model.text.slice(offset + 1), caret: offset });
        for (const { target, caret } of targets) {
          const plan = planTextEdit(model, target, caret);
          counts[plan.kind] += 1;
          if (plan.kind === "edit") await expectRendersAsPlanned(kind, source, key, plan);
          if (plan.kind === "rejected") notes.push(`${name}: rejected ${JSON.stringify(model.text)} -> ${JSON.stringify(target)}`);
        }
      }
      totals[name] = `edit ${counts.edit}, pending ${counts.pending}, rejected ${counts.rejected}`;
    }
    if (sweep) {
      const { writeFileSync } = (await import("node:fs" as string)) as { writeFileSync(path: string, data: string): void };
      writeFileSync(sweep, `${JSON.stringify({ samples, totals, notes, timing: await planTiming() }, null, 2)}\n`);
    } else {
      expect(totals).toMatchSnapshot();
    }
  }, 900_000);
});

/** Median milliseconds to plan one typed character, by how much source the plan parses:
 * the 100 KB fixture as the spike does, and a paragraph of it alone as a block-scoped
 * verification would. */
async function planTiming(): Promise<Record<string, number>> {
  const median = (values: number[]) => [...values].sort((left, right) => left - right)[Math.floor(values.length / 2)];
  const measure = async (source: string) => {
    const { models } = await modelledBlocks("md", source);
    const { model } = models.find((entry) => (entry.model?.text.length ?? 0) > 80) as { model: BlockTextModel };
    const durations: number[] = [];
    for (let run = 0; run < 15; run++) {
      const offset = 20 + run;
      const started = performance.now();
      const plan = planTextEdit(model, `${model.text.slice(0, offset)}x${model.text.slice(offset)}`, offset + 1);
      durations.push(performance.now() - started);
      expect(plan.kind).toBe("edit");
    }
    return Math.round(median(durations) * 100) / 100;
  };
  const paragraph = perf100.split("\n\n").find((block) => block.length > 200 && !block.startsWith("#") && !block.includes("```"))!;
  return { "perf-100kb.md": await measure(perf100), "one paragraph": await measure(`${paragraph}\n`) };
}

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
