import { describe, expect, it } from "vitest";
import changelogEntry from "../../Fixtures/changelog-entry.mdx?raw";
import exportE0Markdown from "../../Fixtures/export-e0-markdown.md?raw";
import exportE0Mdx from "../../Fixtures/export-e0-mdx.mdx?raw";
import exportFMarkdown from "../../Fixtures/export-f-markdown.md?raw";
import exportFMdx from "../../Fixtures/export-f-mdx.mdx?raw";
import kitchenSink from "../../Fixtures/kitchen-sink.md?raw";
import kitchenSinkMdx from "../../Fixtures/kitchen-sink.mdx?raw";
import mathEdgeCases from "../../Fixtures/math-edge-cases.md?raw";
import mathFixture from "../../Fixtures/math.md?raw";
import meetingNotes from "../../Fixtures/meeting-notes.md?raw";
import productPage from "../../Fixtures/product-page.mdx?raw";
import releaseChecklist from "../../Fixtures/release-checklist.md?raw";
import type { PreviewFileKind } from "../src/bridge";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import { type BlockKey, blockForKey, blockKey, candidateBlocks, domOwnText } from "../src/text-edit-dom";
import { type BlockTextModel, modelForBlock } from "../src/text-edit-plan";
import { parseSource, scopeForBlock } from "../src/text-edit-source";
import { type StructurePlan, planBreak, planDrop, planFill, planJoin, planRemove, planReturn } from "../src/text-edit-structure";

// docs/preview-text-editing-design.md, gate PT13: every structure edit planned at sampled
// places of the fixtures is rendered by the shipped pipeline. The blocks it was planned to
// change must show what was planned, and every other block what it showed before.

// The package has no Node types; the sweep reads the environment.
declare const process: { env: Record<string, string | undefined> };

const fixtures: Record<string, string> = {
  "changelog-entry.mdx": changelogEntry,
  "export-e0-markdown.md": exportE0Markdown,
  "export-e0-mdx.mdx": exportE0Mdx,
  "export-f-markdown.md": exportFMarkdown,
  "export-f-mdx.mdx": exportFMdx,
  "kitchen-sink.md": kitchenSink,
  "kitchen-sink.mdx": kitchenSinkMdx,
  "math-edge-cases.md": mathEdgeCases,
  "math.md": mathFixture,
  "meeting-notes.md": meetingNotes,
  "product-page.mdx": productPage,
  "release-checklist.md": releaseChecklist,
};

async function preview(kind: PreviewFileKind, source: string): Promise<HTMLElement> {
  const root = document.createElement("main");
  root.innerHTML = kind === "md" ? await renderMarkdown(source) : await renderMdx(source);
  return root;
}

/** What a block shows, or nothing for a block without text. */
const entry = (element: Element, text = domOwnText(element)) => (text === "" ? [] : [`${element.tagName}:${text}`]);

/** What the blocks with text show, in order. */
function shown(root: Element): string[] {
  return candidateBlocks(root).flatMap((element) => entry(element));
}

type Edit = Extract<StructurePlan, { offset: number }>;

const applied = (source: string, plan: Edit) =>
  source.slice(0, plan.offset) + plan.replacement + source.slice(plan.offset + plan.length);

interface Sample {
  kind: PreviewFileKind;
  source: string;
  before: HTMLElement;
  element: Element;
  key: BlockKey;
  /** The block's model in its own scope, and in a scope with its neighbours. */
  model: BlockTextModel;
  wide: BlockTextModel;
}

/** What `before` shows, with `entries` in the place of the sampled block. */
function expected(sample: Sample, entries: string[]): string[] {
  return candidateBlocks(sample.before).flatMap((element) => (element === sample.element ? entries : entry(element)));
}

/** Renders the edited document. The caret's block must be there with its text. */
async function rendered(sample: Sample, source: string, plan: StructurePlan): Promise<{ root: HTMLElement; caret?: Element }> {
  const root = await preview(sample.kind, source);
  if (plan.kind !== "edit") return { root };
  const caret = blockForKey(root, plan.model.key);
  expect(caret && domOwnText(caret), `the caret's block in ${JSON.stringify(source.slice(plan.offset - 40, plan.offset + 60))}`)
    .toBe(plan.model.text);
  return { root, caret };
}

/** Counts the plan by its kind, and in a sweep by the reason of a refusal too. */
function count(counts: Record<string, number>, operation: string, plan: StructurePlan): void {
  const reason = plan.kind === "rejected" && process.env.PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES ? `: ${plan.reason}` : "";
  const name = `${operation} ${plan.kind}${reason}`;
  counts[name] = (counts[name] ?? 0) + 1;
}

async function checkReturn(sample: Sample, caret: number, counts: Record<string, number>): Promise<void> {
  // At the start of a block, Return plans with the block before it.
  const plan = planReturn(caret === 0 ? sample.wide : sample.model, caret);
  count(counts, "return", plan);
  if (plan.kind === "edit") {
    const { root, caret: made } = await rendered(sample, applied(sample.source, plan), plan);
    expect(shown(root)).toEqual(expected(sample, [...entry(sample.element, plan.stays), ...entry(made!)]));
  } else if (plan.kind === "pending") {
    for (const pending of [plan.block, plan.block.leaving]) {
      const filled = pending && planFill(pending, "x");
      if (!filled || filled.kind !== "edit") continue;
      counts["fill edit"] = (counts["fill edit"] ?? 0) + 1;
      const { root, caret: made } = await rendered(sample, applied(sample.source, filled), filled);
      const blocks = plan.side === "after" ? [sample.element, made!] : [made!, sample.element];
      expect(shown(root)).toEqual(expected(sample, blocks.flatMap((element) => entry(element))));
    }
  }
}

async function checkBreak(sample: Sample, caret: number, counts: Record<string, number>): Promise<void> {
  const atEnd = caret === sample.model.text.length;
  const plan = planBreak(sample.model, caret, undefined, atEnd ? "x" : "");
  count(counts, "break", plan);
  if (plan.kind !== "edit") return;
  const { root, caret: made } = await rendered(sample, applied(sample.source, plan), plan);
  expect(made!.querySelectorAll("br").length).toBe(sample.element.querySelectorAll("br").length + 1);
  expect(shown(root)).toEqual(expected(sample, entry(made!)));
}

async function checkJoin(sample: Sample, counts: Record<string, number>): Promise<void> {
  const plan = planJoin(sample.wide.scope, sample.key);
  count(counts, "join", plan);
  if (plan.kind !== "edit") return;
  const previous = blockForKey(sample.before, plan.model.key)!;
  expect(plan.model.text).toBe(domOwnText(previous) + sample.model.text);
  const { root } = await rendered(sample, applied(sample.source, plan), plan);
  const joined = candidateBlocks(sample.before).flatMap((element) =>
    (element === sample.element ? [] : element === previous ? entry(previous, plan.model.text) : entry(element)));
  expect(shown(root)).toEqual(joined);
}

async function checkRemove(sample: Sample, counts: Record<string, number>): Promise<void> {
  const plan = planRemove(sample.wide.scope, sample.key);
  count(counts, "remove", plan);
  if (plan.kind !== "removed") return;
  const without = applied(sample.source, plan);
  expect(shown((await rendered(sample, without, plan)).root)).toEqual(expected(sample, []));
  // Its next text writes it back where it was, as the block it was.
  const filled = planFill(plan.block, "x");
  if (filled.kind !== "edit") throw new Error(`a removed block is not written back: ${JSON.stringify(filled)}`);
  const { root } = await rendered(sample, applied(without, filled), filled);
  expect(shown(root)).toEqual(expected(sample, entry(sample.element, "x")));
  // Backspace in what is left of it removes its marker too.
  const dropped = planDrop(plan.block);
  if (plan.block.inside && plan.block.kind !== "paragraph") count(counts, "drop", dropped);
  if (dropped.kind === "dropped") {
    expect(shown((await rendered(sample, applied(without, dropped), dropped)).root)).toEqual(expected(sample, []));
  }
}

describe("preview structure edits: fixtures", () => {
  // PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES=<n> samples more blocks of each fixture.
  it("renders every accepted structure edit as planned", async () => {
    const samples = Number(process.env.PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES ?? 5);
    const totals: Record<string, Record<string, number>> = {};
    for (const [name, source] of Object.entries(fixtures)) {
      const kind: PreviewFileKind = name.endsWith(".mdx") ? "mdx" : "md";
      const before = await preview(kind, source);
      const tree = parseSource(kind, source);
      const region = { source, offset: 0, line: 1 };
      const usable: Sample[] = [];
      for (const element of candidateBlocks(before)) {
        const text = domOwnText(element);
        const key = blockKey(before, element);
        const scope = key && text !== "" ? scopeForBlock(kind, region, key, tree) : undefined;
        const wideScope = key && scope ? scopeForBlock(kind, region, key, tree, 1) : undefined;
        const model = scope && modelForBlock(scope, key!, text);
        const wide = wideScope && modelForBlock(wideScope, key!, text);
        if (key && model && wide) usable.push({ kind, source, before, element, key, model, wide });
      }
      const random = generator(name.length * 104729);
      const counts: Record<string, number> = {};
      for (let index = 0; index < samples && usable.length > 0; index++) {
        const sample = usable[Math.floor(random() * usable.length)];
        const length = sample.model.text.length;
        for (const caret of new Set([Math.floor(random() * (length + 1)), length])) {
          await checkReturn(sample, caret, counts);
          await checkBreak(sample, caret, counts);
        }
        await checkJoin(sample, counts);
        await checkRemove(sample, counts);
      }
      totals[name] = Object.fromEntries(Object.entries(counts).sort(([left], [right]) => left.localeCompare(right)));
    }
    if (process.env.PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES) console.log(JSON.stringify(totals, null, 1));
    else expect(totals).toMatchSnapshot();
  }, 900_000);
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
