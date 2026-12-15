// SPIKE: preview text editing, Spike C (docs/preview-text-editing-design.md).
//
// Maps the text a rendered preview block shows to UTF-16 ranges of the Markdown source and
// plans the source edit for a change of that text. Nothing imports this file, so it is not
// in the bundle. It parses the whole document for every candidate edit, which a production
// implementation must not do.

import remarkGfm from "remark-gfm";
import remarkMath from "remark-math";
import remarkMdx from "remark-mdx";
import remarkParse from "remark-parse";
import { type Processor, unified } from "unified";
import type { PreviewFileKind } from "./bridge";
import { remarkClosedFrontmatter } from "./frontmatter";
import { type BlockKey, sourceTypeForTag } from "./text-edit-spike-dom";

export interface SourceNode {
  type: string;
  value?: string;
  children?: SourceNode[];
  position?: {
    start: { line: number; offset?: number };
    end: { line: number; offset?: number };
  };
  [key: string]: unknown;
}

/** One mdast `text` node of a block, as a range of the block's own text. */
export interface TextRun {
  node: SourceNode;
  textStart: number;
  textEnd: number;
  /** Source offsets of each character's representation (an escape covers two units).
   * Undefined when the value does not align with its source, e.g. a character reference. */
  charStart?: number[];
  charEnd?: number[];
}

export interface BlockTextModel {
  fileKind: PreviewFileKind;
  source: string;
  tree: SourceNode;
  key: BlockKey;
  /** The block's own text: what its preview element shows outside islands. */
  text: string;
  runs: TextRun[];
}

export type TextEditPlan =
  | {
      kind: "edit";
      /** UTF-16 range of `model.source` and its replacement. */
      offset: number;
      length: number;
      replacement: string;
      source: string;
      model: BlockTextModel;
      /** Trailing whitespace before the caret that stays in the DOM only. */
      pending: number;
    }
  | { kind: "pending"; pending: number }
  | { kind: "rejected"; reason: string };

/**
 * Drops the tree transforms of the Markdown extensions registered so far. remark-gfm has
 * one: it links `www.x` and `a@b.c` left in text nodes, and the text nodes it makes have no
 * positions. Without it those links are missing from the tree, and their text keeps its
 * source range. The preview shows the same text either way.
 */
function withoutTextTransforms(this: Processor) {
  const data = this.data() as { fromMarkdownExtensions?: unknown[] };
  const strip = (extension: unknown): unknown =>
    Array.isArray(extension) ? extension.map(strip) : { ...(extension as object), transforms: undefined };
  data.fromMarkdownExtensions = (data.fromMarkdownExtensions ?? []).map(strip);
}

const parsers = {
  md: unified().use(remarkParse).use(remarkGfm).use(withoutTextTransforms).use(remarkClosedFrontmatter).use(remarkMath),
  mdx: unified().use(remarkParse).use(remarkMdx).use(remarkGfm).use(withoutTextTransforms).use(remarkClosedFrontmatter).use(remarkMath),
};

/** The mdast the preview pipeline parses, before any transform. Throws on an MDX error. */
export function parseSource(fileKind: PreviewFileKind, source: string): SourceNode {
  return parsers[fileKind].parse(source) as unknown as SourceNode;
}

/**
 * The model of one block, or undefined when the source has no such block or its text nodes
 * do not spell `ownText`. An undefined model means the block is read-only.
 */
export function modelForBlock(
  fileKind: PreviewFileKind,
  source: string,
  key: BlockKey,
  ownText: string,
  tree: SourceNode = parseSource(fileKind, source),
): BlockTextModel | undefined {
  const block = findSourceBlock(tree, key);
  if (!block) return undefined;
  const runs: TextRun[] = [];
  let length = 0;
  let text = "";
  collectRuns(block, (node) => {
    const value = node.value ?? "";
    const from = node.position?.start.offset;
    const to = node.position?.end.offset;
    const aligned = from === undefined || to === undefined ? undefined : alignRun(value, source, from, to);
    runs.push({ node, textStart: length, textEnd: length + value.length, charStart: aligned?.start, charEnd: aligned?.end });
    length += value.length;
    text += value;
  });
  if (text !== ownText) return undefined;
  return { fileKind, source, tree, key, text, runs };
}

function findSourceBlock(tree: SourceNode, key: BlockKey): SourceNode | undefined {
  const type = sourceTypeForTag[key.tag];
  let remaining = key.ordinal;
  let found: SourceNode | undefined;
  const visit = (node: SourceNode): boolean => {
    if (node.type === type && node.position?.start.line === key.line) {
      if (remaining === 0) {
        found = node;
        return true;
      }
      remaining -= 1;
    }
    return (node.children ?? []).some(visit);
  };
  visit(tree);
  return found;
}

const transparentSourceTypes = new Set(["delete", "emphasis", "link", "strong"]);

function collectRuns(block: SourceNode, add: (node: SourceNode) => void): void {
  const visit = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (child.type === "text") add(child);
      else if (transparentSourceTypes.has(child.type)) visit(child);
      // A tight list item shows its paragraphs' text as its own.
      else if (block.type === "listItem" && node === block && child.type === "paragraph") visit(child);
    }
  };
  visit(block);
}

const asciiPunctuation = /[!-/:-@[-`{-~]/;

/** Source offsets of each character of a text node's value, or undefined when the value
 * and its source differ by more than escapes and dropped line prefixes or suffixes. */
function alignRun(value: string, source: string, from: number, to: number): { start: number[]; end: number[] } | undefined {
  const start: number[] = [];
  const end: number[] = [];
  let offset = from;
  for (let index = 0; index < value.length; index++) {
    const character = value[index];
    for (;;) {
      if (offset >= to) return undefined;
      const unit = source[offset];
      if (unit === "\\" && offset + 1 < to && source[offset + 1] === character && asciiPunctuation.test(character)) {
        start.push(offset);
        end.push(offset + 2);
        offset += 2;
        break;
      }
      if (unit === character) {
        start.push(offset);
        end.push(offset + 1);
        offset += 1;
        break;
      }
      const beforeLineEnding = character === "\n" && (unit === " " || unit === "\t" || unit === "\r");
      const linePrefix = index > 0 && value[index - 1] === "\n" && (unit === " " || unit === "\t" || unit === ">");
      if (!beforeLineEnding && !linePrefix) return undefined;
      offset += 1;
    }
  }
  return { start, end };
}

/**
 * Plans the source edit that makes the block show `target`. `caret` is the caret's offset
 * in `target` after the change. Whitespace typed just before the caret that Markdown would
 * drop or that would break a construct stays pending: it is in the DOM, not in the source,
 * and joins the next edit.
 */
export function planTextEdit(model: BlockTextModel, target: string, caret: number, preferredRun?: number): TextEditPlan {
  if (target === model.text) return { kind: "rejected", reason: "unchanged" };
  const exact = planExact(model, target, caret, preferredRun);
  if (exact) return { ...exact, pending: 0 };

  let start = caret;
  while (start > 0 && (target[start - 1] === " " || target[start - 1] === "\u00A0")) start -= 1;
  const pending = caret - start;
  if (pending === 0) return { kind: "rejected", reason: "no source edit renders this text" };
  const trimmed = target.slice(0, start) + target.slice(caret);
  if (trimmed === model.text) return { kind: "pending", pending };
  const plan = planExact(model, trimmed, start, preferredRun);
  return plan ? { ...plan, pending } : { kind: "rejected", reason: "no source edit renders this text" };
}

function planExact(
  model: BlockTextModel,
  target: string,
  caret: number,
  preferredRun: number | undefined,
): { kind: "edit"; offset: number; length: number; replacement: string; source: string; model: BlockTextModel } | undefined {
  const current = model.text;
  const suffix = Math.min(commonSuffix(current, target), target.length - caret);
  const prefix = Math.min(commonPrefix(current, target), current.length - suffix, target.length - suffix);
  const removedEnd = current.length - suffix;
  const inserted = target.slice(prefix, target.length - suffix);
  // A line ending would start or join blocks: the first version edits text inside a block.
  if (/[\n\r]/.test(inserted)) return undefined;

  for (const runIndex of candidateRuns(model, prefix, removedEnd, preferredRun)) {
    const run = model.runs[runIndex];
    const { charStart, charEnd } = run;
    if (!charStart || !charEnd) continue;
    const value = run.node.value ?? "";
    const from = prefix - run.textStart;
    const to = removedEnd - run.textStart;
    if (value.slice(0, from) + inserted + value.slice(to) === "") continue;

    const starts = unique([from > 0 ? charEnd[from - 1] : charStart[0], from < value.length ? charStart[from] : charEnd[value.length - 1]]);
    const ends = to === from ? [undefined] : unique([charEnd[to - 1], to < value.length ? charStart[to] : charEnd[to - 1]]);
    for (const rangeStart of to === from ? starts : unique([charStart[from], ...starts])) {
      for (const rangeEnd of ends) {
        const end = rangeEnd ?? rangeStart;
        if (end < rangeStart) continue;
        for (const candidate of replacements(model.source, inserted, value, from, charStart, charEnd, rangeStart)) {
          const source = model.source.slice(0, candidate.offset) + candidate.replacement + model.source.slice(end);
          const next = verified(model, source, target);
          if (next) {
            return { kind: "edit", offset: candidate.offset, length: end - candidate.offset, replacement: candidate.replacement, source, model: next };
          }
        }
      }
    }
  }
  return undefined;
}

function candidateRuns(model: BlockTextModel, from: number, to: number, preferredRun: number | undefined): number[] {
  const runs = model.runs;
  const containing = (offset: number) => runs.findIndex((run) => offset >= run.textStart && offset < run.textEnd);
  if (to > from) {
    const first = containing(from);
    return first >= 0 && containing(to - 1) === first ? [first] : [];
  }
  const candidates = unique([from > 0 ? containing(from - 1) : -1, containing(from)].filter((index) => index >= 0));
  return preferredRun !== undefined && candidates.includes(preferredRun)
    ? [preferredRun, ...candidates.filter((index) => index !== preferredRun)]
    : candidates;
}

/** The inserted text as typed, then with its punctuation escaped, then with the character
 * before it escaped too (`1.` + space, `www.` + a letter), then with the nearest earlier
 * occurrence of a typed punctuation character escaped (the backtick that would open a code
 * span: a backslash does not escape its closing backtick). */
function replacements(
  source: string,
  inserted: string,
  value: string,
  from: number,
  charStart: number[],
  charEnd: number[],
  rangeStart: number,
): Array<{ offset: number; replacement: string }> {
  const escaped = inserted.replace(new RegExp(asciiPunctuation.source, "g"), "\\$&");
  const candidates = [{ offset: rangeStart, replacement: inserted }];
  if (escaped !== inserted) candidates.push({ offset: rangeStart, replacement: escaped });
  const isBare = (index: number) => asciiPunctuation.test(value[index]) && charEnd[index] - charStart[index] === 1;
  const escapingFrom = (index: number) => ({
    offset: charStart[index],
    replacement: `\\${source.slice(charStart[index], rangeStart)}${escaped}`,
  });
  const previous = from - 1;
  if (inserted && previous >= 0 && isBare(previous) && charEnd[previous] === rangeStart) candidates.push(escapingFrom(previous));
  if (inserted.length === 1 && asciiPunctuation.test(inserted)) {
    for (let index = previous; index >= 0; index--) {
      if (value[index] === inserted && isBare(index) && charEnd[index] <= rangeStart) {
        if (index !== previous || charEnd[previous] !== rangeStart) candidates.push(escapingFrom(index));
        break;
      }
    }
  }
  return candidates;
}

/**
 * The model of the same block in `source`, when that source shows `text` in the block and
 * changes nothing else: the tree outside the block and the block's islands are the same.
 * The block's inline structure may differ. `www.e` becomes a link whatever is escaped, and
 * it shows the same text.
 */
function verified(model: BlockTextModel, source: string, text: string): BlockTextModel | undefined {
  let tree: SourceNode;
  try {
    tree = parseSource(model.fileKind, source);
  } catch {
    return undefined;
  }
  const block = findSourceBlock(tree, model.key);
  const previous = findSourceBlock(model.tree, model.key);
  if (!block || !previous) return undefined;
  if (signature(tree, block) !== signature(model.tree, previous) || islands(block) !== islands(previous)) return undefined;
  // There is a model only when the block's text nodes spell `text`. A typed `*b*` shows
  // `b`, and a typed `[x]` that a definition elsewhere makes a reference is an island.
  return modelForBlock(model.fileKind, source, model.key, text, tree);
}

const withoutPositions = (key: string, value: unknown) => (key === "position" || key === "data" ? undefined : value);

/** The tree without positions, and without the content of `opaque`. */
function signature(node: SourceNode, opaque?: SourceNode): string {
  if (node === opaque) return "{opaque}";
  const fields = Object.keys(node)
    .filter((key) => key !== "position" && key !== "children" && key !== "data")
    .sort()
    .map((key) => `${key}:${JSON.stringify(node[key], withoutPositions)}`);
  const children = (node.children ?? []).map((child) => signature(child, opaque));
  return `{${fields.join(",")}[${children.join(",")}]}`;
}

/** What a block shows besides its own text: inline code, math, images, references. */
function islands(block: SourceNode): string {
  const found: string[] = [];
  const visit = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (child.type === "text") continue;
      if (transparentSourceTypes.has(child.type) || (block.type === "listItem" && node === block && child.type === "paragraph")) visit(child);
      else found.push(signature(child));
    }
  };
  visit(block);
  return found.join(",");
}

function commonPrefix(left: string, right: string): number {
  const limit = Math.min(left.length, right.length);
  let length = 0;
  while (length < limit && left[length] === right[length]) length += 1;
  return length;
}

function commonSuffix(left: string, right: string): number {
  const limit = Math.min(left.length, right.length);
  let length = 0;
  while (length < limit && left[left.length - 1 - length] === right[right.length - 1 - length]) length += 1;
  return length;
}

function unique<T>(values: T[]): T[] {
  return Array.from(new Set(values));
}
