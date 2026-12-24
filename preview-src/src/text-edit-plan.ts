// Preview text editing (docs/preview-text-editing-design.md §2.3, §2.4): maps the text a
// preview block shows to UTF-16 ranges of the Markdown source, and plans the source edit
// for a change of that text.

import type { BlockKey } from "./text-edit-dom";
import {
  type EditScope,
  type SourceNode,
  collectRuns,
  findSourceBlock,
  formattingKey,
  islands,
  ownTree,
  parseScope,
  signature,
} from "./text-edit-source";

/** One mdast `text` node of a block, as a range of the block's own text. */
export interface TextRun {
  node: SourceNode;
  textStart: number;
  textEnd: number;
  /** Offsets in the scope's source of each character's representation (an escape covers
   * two units). Undefined when the value does not align with its source, as with a
   * character reference: the run is then read-only. */
  charStart?: number[];
  charEnd?: number[];
  /** The formatting around the run (`formattingKey`): runs with the same key are inside the
   * same emphasis, strong, delete and link elements, literal autolinks aside. */
  formatting: string;
}

export interface BlockTextModel {
  scope: EditScope;
  key: BlockKey;
  /** The block's own text: what its preview element shows outside islands. */
  text: string;
  runs: TextRun[];
  /** The scope's tree outside the block, and the block's islands. An edit keeps both. */
  outside: string;
  islands: string;
  /** Where in `text` the soft line breaks a `preserve` page shows as `<br>` are. They are
   * not in `text`, so an edit keeps them where they are. Empty with `standard`, where a
   * soft line break is the LF in `text`. */
  breaks: number[];
}

export type TextEditPlan =
  | {
      kind: "edit";
      /** UTF-16 range of the document and its replacement. */
      offset: number;
      length: number;
      replacement: string;
      /** The block after the edit. */
      model: BlockTextModel;
      /** Whitespace before the caret that stays in the DOM only. */
      pending: number;
    }
  | { kind: "pending"; pending: number }
  | { kind: "rejected"; reason: string };

/**
 * The model of the block `key` names in `scope`, or undefined when the scope has no such
 * block or its text nodes do not spell `ownText`, the text the preview shows. A block
 * without a model is read-only.
 */
export function modelForBlock(scope: EditScope, key: BlockKey, ownText: string): BlockTextModel | undefined {
  try {
    return modelIn(scope, parseScope(scope), key, ownText);
  } catch {
    return undefined;
  }
}

/** `modelForBlock` for a caller that has the scope's tree. */
export function modelIn(scope: EditScope, tree: SourceNode, key: BlockKey, ownText: string): BlockTextModel | undefined {
  const block = findSourceBlock(tree, key, scope.line);
  if (!block) return undefined;
  const numbers = new Map<SourceNode, number>();
  const runs: TextRun[] = [];
  const breaks: number[] = [];
  const preserve = scope.lineBreaks === "preserve";
  let text = "";
  collectRuns(block, (node, ancestors) => {
    // micromark keeps a soft line break's CR LF or CR in the value. Parsing the preview's
    // HTML turns both into LF, so the block shows LF.
    const value = (node.value ?? "").replace(/\r\n?/g, "\n");
    const from = node.position?.start.offset;
    const to = node.position?.end.offset;
    const aligned = from === undefined || to === undefined ? undefined : alignRun(value, scope.source, from, to);
    const formatting = formattingKey(ancestors, scope.source, numbers);
    // With `preserve` the page shows each line ending in a text node as a `<br>`
    // (`remarkLineBreaks`), which is not own text: each line of the value is a run of its
    // own, and the line ending's source belongs to no character, as an island's does.
    const lines = preserve ? value.split("\n") : [value];
    let at = 0;
    for (const [index, line] of lines.entries()) {
      if (index > 0) breaks.push(text.length);
      if (line !== "" || lines.length === 1) {
        runs.push({
          node,
          textStart: text.length,
          textEnd: text.length + line.length,
          charStart: aligned?.start.slice(at, at + line.length),
          charEnd: aligned?.end.slice(at, at + line.length),
          formatting,
        });
      }
      text += line;
      at += line.length + 1;
    }
  });
  if (text !== ownText) return undefined;
  return { scope, key, text, runs, outside: signature(ownTree(tree, scope), block), islands: islands(block), breaks };
}

const asciiPunctuation = /[!-/:-@[-`{-~]/;

/** Source offsets of each character of a text node's value, its line endings LF, or
 * undefined when the value and its source differ by more than escapes, the form of a line
 * ending and dropped line prefixes or suffixes. */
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
      if (character === "\n" && unit === "\r") {
        const width = offset + 1 < to && source[offset + 1] === "\n" ? 2 : 1;
        start.push(offset);
        end.push(offset + width);
        offset += width;
        break;
      }
      const beforeLineEnding = character === "\n" && (unit === " " || unit === "\t");
      const linePrefix = index > 0 && value[index - 1] === "\n" && (unit === " " || unit === "\t" || unit === ">");
      if (!beforeLineEnding && !linePrefix) return undefined;
      offset += 1;
    }
  }
  // Source left over is not a dropped prefix or suffix: a character reference at the end of
  // the value (`a &amp;`) has its first unit taken for the character it stands for.
  return offset === to ? { start, end } : undefined;
}

/**
 * Plans the source edit that makes the block show `target`. `caret` is the caret's offset
 * in `target` after the change, and `preferredRun` the run of the text node the change was
 * made in, which decides between the two sides of a formatting boundary. Whitespace typed
 * just before the caret that Markdown would drop or that would break a construct stays
 * pending: it is in the DOM, not in the source, and joins the next edit.
 */
export function planTextEdit(model: BlockTextModel, target: string, caret: number, preferredRun?: number): TextEditPlan {
  if (target === model.text) return { kind: "rejected", reason: "unchanged" };
  const exact = planExact(model, target, caret, preferredRun);
  if (exact) return { ...exact, pending: 0 };

  let start = caret;
  while (start > 0 && (target[start - 1] === " " || target[start - 1] === "\u00A0")) start -= 1;
  const pending = caret - start;
  if (pending === 0) return { kind: "rejected", reason: "no source edit shows this text" };
  const trimmed = target.slice(0, start) + target.slice(caret);
  if (trimmed === model.text) return { kind: "pending", pending };
  const plan = planExact(model, trimmed, start, preferredRun);
  return plan ? { ...plan, pending } : { kind: "rejected", reason: "no source edit shows this text" };
}

function planExact(
  model: BlockTextModel,
  target: string,
  caret: number,
  preferredRun: number | undefined,
): { kind: "edit"; offset: number; length: number; replacement: string; model: BlockTextModel } | undefined {
  const current = model.text;
  const source = model.scope.source;
  const { prefix, suffix } = unchangedEnds(current, target, caret);
  const removedEnd = current.length - suffix;
  const inserted = target.slice(prefix, target.length - suffix);
  // Return is planned on its own (§2.10): a line ending in text would start or join blocks.
  // In Unicode mode the surrogate range catches only unpaired units (e.g. a
  // malformed input range deleting half a scalar).
  if (/[\n\r\uD800-\uDFFF]/u.test(inserted)) return undefined;

  for (const runIndex of candidateRuns(model, prefix, removedEnd, preferredRun)) {
    const run = model.runs[runIndex];
    const { charStart, charEnd } = run;
    if (!charStart || !charEnd) continue;
    const value = current.slice(run.textStart, run.textEnd);
    // The text the edit leaves keeps its formatting, and the typed text takes the run's. A
    // `*` typed at the end of bold `b` must not land after the bold (`**b***`).
    const formatting = formattingAfter(model, prefix, removedEnd, inserted.length, run.formatting);
    // A run never spans a `preserve` line break: the breaks after it move with the edit.
    const breaks = model.breaks.map((offset) => (offset >= run.textEnd ? offset + inserted.length - (removedEnd - prefix) : offset));
    const from = prefix - run.textStart;
    const to = removedEnd - run.textStart;
    if (value.slice(0, from) + inserted + value.slice(to) === "") continue;

    // Where Markdown dropped a line prefix or suffix, the position before a character and
    // the position after the one before it differ. Verification picks the one that shows.
    const starts = unique([from > 0 ? charEnd[from - 1] : charStart[0], from < value.length ? charStart[from] : charEnd[value.length - 1]]);
    const ends = to === from ? [undefined] : unique([charEnd[to - 1], to < value.length ? charStart[to] : charEnd[to - 1]]);
    for (const rangeStart of to === from ? starts : unique([charStart[from], ...starts])) {
      for (const rangeEnd of ends) {
        const end = rangeEnd ?? rangeStart;
        if (end < rangeStart) continue;
        for (const candidate of replacements(source, inserted, value, from, charStart, charEnd, rangeStart)) {
          const next = verified(model, source.slice(0, candidate.offset) + candidate.replacement + source.slice(end), target, formatting, breaks);
          if (next) {
            return {
              kind: "edit",
              offset: model.scope.offset + candidate.offset,
              length: end - candidate.offset,
              replacement: candidate.replacement,
              model: next,
            };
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
 * before it escaped too (`1.` + space), then with the nearest earlier occurrence of a typed
 * punctuation character escaped (the backtick that would open a code span: a backslash
 * does not escape its closing backtick). */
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
 * The model of the same block with `source` as its scope, when that source shows `text` in
 * the block, each character formatted as `formatting` says, its `preserve` line breaks at
 * `breaks`, and changes nothing else: the scope's tree outside the block and the block's
 * islands are the same. The block's inline
 * structure may differ where the formatting does not: `www.e` becomes a link whatever is
 * escaped, and `formattingKey` leaves such links out.
 */
function verified(model: BlockTextModel, source: string, text: string, formatting: string[], breaks: number[]): BlockTextModel | undefined {
  // There is a model only when the block's text nodes spell `text`. A typed `*b*` shows
  // `b`, and a typed `[x]` that a definition makes a reference is an island.
  const next = modelForBlock({ ...model.scope, source }, model.key, text);
  if (!next || next.outside !== model.outside || next.islands !== model.islands) return undefined;
  if (next.breaks.join(",") !== breaks.join(",")) return undefined;
  for (const run of next.runs) {
    for (let index = run.textStart; index < run.textEnd; index++) if (formatting[index] !== run.formatting) return undefined;
  }
  return next;
}

/** The formatting of each character of the block's text after the characters `from` to
 * `to` are replaced by `length` characters formatted as `inserted`. */
function formattingAfter(model: BlockTextModel, from: number, to: number, length: number, inserted: string): string[] {
  const before: string[] = [];
  for (const run of model.runs) for (let index = run.textStart; index < run.textEnd; index++) before.push(run.formatting);
  return [...before.slice(0, from), ...Array<string>(length).fill(inserted), ...before.slice(to)];
}

/** The source plan, DOM patch and composition must agree on the same UTF-16
 * cuts. Limit the suffix by the caret before aligning either end to a scalar. */
export function unchangedEnds(before: string, after: string, caret: number) {
  const suffix = commonSuffix(before, after, after.length - caret);
  const prefix = commonPrefix(before, after, Math.min(before.length, after.length) - suffix);
  return { prefix, suffix };
}

function splitsPair(text: string, offset: number): boolean {
  const high = text.charCodeAt(offset - 1);
  const low = text.charCodeAt(offset);
  return high >= 0xd800 && high <= 0xdbff && low >= 0xdc00 && low <= 0xdfff;
}

export function commonPrefix(left: string, right: string, maximum = Infinity): number {
  const limit = Math.min(left.length, right.length, maximum);
  let length = 0;
  while (length < limit && left[length] === right[length]) length += 1;
  return splitsPair(left, length) || splitsPair(right, length) ? length - 1 : length;
}

export function commonSuffix(left: string, right: string, maximum = Infinity): number {
  const limit = Math.min(left.length, right.length, maximum);
  let length = 0;
  while (length < limit && left[left.length - 1 - length] === right[right.length - 1 - length]) length += 1;
  return splitsPair(left, left.length - length) || splitsPair(right, right.length - length) ? length - 1 : length;
}

function unique<T>(values: T[]): T[] {
  return Array.from(new Set(values));
}
