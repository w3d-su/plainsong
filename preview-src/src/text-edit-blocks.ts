// Preview text editing (docs/preview-text-editing-design.md §2.10): what an edit that
// changes which blocks there are needs to know about the source. A unit is a block among
// its siblings (a paragraph, a heading, a list item), and its lines have a prefix that
// what it is in gives them: `>` in a block quote, indentation in a list item.

import type { BlockKey } from "./text-edit-dom";
import type { BlockTextModel } from "./text-edit-plan";
import { type SourceNode, isFormatting, sourceStart } from "./text-edit-source";

export const startOf = (node: SourceNode): number => node.position?.start.offset ?? 0;
export const endOf = (node: SourceNode): number => node.position?.end.offset ?? 0;

export interface Unit {
  kind: "paragraph" | "heading" | "item";
  /** The node that is one block among its siblings: the paragraph, the heading, the item. */
  node: SourceNode;
  parent: SourceNode;
  /** The node that has the text: `node`, or the item's paragraph. */
  content: SourceNode;
}

/** The nodes from `root` down to the parent of `target`. */
export function ancestorsOf(root: SourceNode, target: SourceNode): SourceNode[] | undefined {
  if (root === target) return [];
  for (const child of root.children ?? []) {
    const path = ancestorsOf(child, target);
    if (path) return [root, ...path];
  }
  return undefined;
}

/**
 * The unit `block` is or is the text of. Undefined for what the first version does not
 * restructure: a table cell, a setext heading, and a list item with more in it than one
 * paragraph.
 */
export function unitOf(tree: SourceNode, block: SourceNode, source: string): Unit | undefined {
  const path = ancestorsOf(tree, block);
  const parent = path?.[path.length - 1];
  if (!path || !parent) return undefined;
  if (block.type === "heading") {
    return source[startOf(block)] === "#" ? { kind: "heading", node: block, parent, content: block } : undefined;
  }
  if (block.type === "listItem") {
    const only = block.children?.length === 1 && block.children[0].type === "paragraph" ? block.children[0] : undefined;
    return only && { kind: "item", node: block, parent, content: only };
  }
  if (block.type !== "paragraph") return undefined;
  if (parent.type !== "listItem") return { kind: "paragraph", node: block, parent, content: block };
  const list = path[path.length - 2];
  return parent.children?.length === 1 && list ? { kind: "item", node: parent, parent: list, content: block } : undefined;
}

/** Whether the preview wraps the text of the list's items in paragraphs, as
 * mdast-util-to-hast decides it. */
export function isLoose(list: SourceNode): boolean {
  return list.spread === true || (list.children ?? []).some((item) =>
    item.spread === true || (item.spread == null && (item.children?.length ?? 0) > 1));
}

/** The node of a unit that the preview makes an editable element of. */
export function blockOf(unit: Unit): SourceNode {
  return unit.kind === "item" && !isLoose(unit.parent) ? unit.node : unit.content;
}

/** The key of the preview element made from `node`, whose positions count lines from
 * `firstLine` of the document. */
export function keyOf(tree: SourceNode, node: SourceNode, firstLine: number): BlockKey {
  const tag = node.type === "heading" ? `h${String(node.depth)}` : node.type === "listItem" ? "li" : "p";
  const line = node.position?.start.line ?? 1;
  let ordinal = 0;
  const visit = (candidate: SourceNode): boolean => {
    if (candidate === node) return true;
    if (candidate.type === node.type && candidate.position?.start.line === line) ordinal += 1;
    return (candidate.children ?? []).some(visit);
  };
  visit(tree);
  return { tag, line: line + firstLine - 1, ordinal };
}

/** The start of the line `offset` is on. The first line starts after a U+FEFF that starts the
 * document: it is no part of the line's prefix. */
export function lineStartOf(source: string, offset: number): number {
  const first = sourceStart(source);
  let index = offset;
  while (index > first && source[index - 1] !== "\n" && source[index - 1] !== "\r") index -= 1;
  return index;
}

/** What a new line needs before its text to be in what the line of `offset` is in: the
 * block quote markers of that line, and spaces for everything else before `offset`. */
export function linePrefix(source: string, offset: number): string {
  return source.slice(lineStartOf(source, offset), offset).replace(/[^>\s]/g, " ");
}

const isBlank = (character: string | undefined) => character === " " || character === "\t";

/** `offset` moved back over the blanks before it, and over a line that has only its
 * prefix so far, to the end of the text before. */
export function beforeBlanks(source: string, offset: number): number {
  let from = offset;
  for (;;) {
    while (from > 0 && isBlank(source[from - 1])) from -= 1;
    const start = lineStartOf(source, from);
    if (start === sourceStart(source) || !/^[> \t]*$/.test(source.slice(start, from))) return from;
    from = start - (source[start - 1] === "\n" && source[start - 2] === "\r" ? 2 : 1);
  }
}

/** `offset` moved on over the blanks after it, and over a line ending and the prefix of
 * the next line, to the start of the text after. */
export function afterBlanks(source: string, offset: number): number {
  let to = offset;
  for (;;) {
    while (isBlank(source[to])) to += 1;
    const ending = source.startsWith("\r\n", to) ? 2 : source[to] === "\n" || source[to] === "\r" ? 1 : 0;
    if (ending === 0) return to;
    to += ending;
    while (isBlank(source[to]) || source[to] === ">") to += 1;
  }
}

/** A place in the source to cut a block in two, and the formatting to end before the cut
 * and start again after it. */
export interface Cut {
  from: number;
  to: number;
  close: string;
  open: string;
  /** The block's own text before and after the cut, without the blanks the cut drops. */
  stays: string;
  moves: string;
}

/**
 * The cuts for a caret at `caret` of the block's own text, the one in the caret's run
 * first. A caret at the edge of formatting is cut outside it. Blanks at the cut go: a
 * paragraph neither ends nor starts with them.
 */
export function cutsAt(model: BlockTextModel, block: SourceNode, caret: number, preferredRun?: number): Cut[] {
  const source = model.scope.source;
  const formatting: SourceNode[] = [];
  const collect = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (isFormatting(child) && child.children?.length) formatting.push(child);
      collect(child);
    }
  };
  collect(block);
  const contentStart = (node: SourceNode) => startOf((node.children ?? [])[0]);
  const contentEnd = (node: SourceNode) => endOf((node.children ?? [])[(node.children ?? []).length - 1]);

  const indices = model.runs.map((_, index) => index)
    .filter((index) => model.runs[index].charStart && model.runs[index].textStart <= caret && caret <= model.runs[index].textEnd);
  if (preferredRun !== undefined && indices.includes(preferredRun)) {
    indices.splice(indices.indexOf(preferredRun), 1);
    indices.unshift(preferredRun);
  }
  const cuts: Cut[] = [];
  for (const index of indices) {
    const run = model.runs[index];
    const offset = caret - run.textStart;
    let at = offset < run.textEnd - run.textStart ? run.charStart![offset] : run.charEnd![offset - 1];
    // Innermost first: out of each formatting the caret is at the edge of.
    for (const node of [...formatting].reverse()) {
      if (at === contentStart(node)) at = startOf(node);
      else if (at === contentEnd(node)) at = endOf(node);
    }
    const from = beforeBlanks(source, at);
    const to = afterBlanks(source, at);
    const around = formatting.filter((node) => contentStart(node) < from && to < contentEnd(node));
    // The blanks the cut drops are characters of the text only where a run has them: the
    // prefix of a line is not, and neither is what is next to an island.
    const dropped = (first: number, last: number) => model.runs.reduce((count, other) =>
      count + (other.charStart ?? []).filter((place) => first <= place && place < last).length, 0);
    const cut = {
      from,
      to,
      close: [...around].reverse().map((node) => source.slice(contentEnd(node), endOf(node))).join(""),
      open: around.map((node) => source.slice(startOf(node), contentStart(node))).join(""),
      stays: model.text.slice(0, caret - dropped(from, at)),
      moves: model.text.slice(caret + dropped(at, to)),
    };
    if (!cuts.some((other) => other.from === cut.from && other.to === cut.to)) cuts.push(cut);
  }
  return cuts;
}

const asciiPunctuation = /[!-/:-@[-`{-~]/;
const orderedMarker = /^(\d{1,9})([.)])/;

/**
 * Ways to write text that starts a line so that it stays text: as it is, with its first
 * character escaped (`#`, `-`, `>`), and with the delimiter of a number escaped (`1.`).
 * Each is what replaces the first `skip` characters of the text.
 */
export function lineStartGuards(text: string): Array<{ skip: number; guard: string }> {
  const guards = [{ skip: 0, guard: "" }];
  if (asciiPunctuation.test(text[0] ?? "")) guards.push({ skip: 0, guard: "\\" });
  const number = orderedMarker.exec(text);
  if (number) guards.push({ skip: number[1].length, guard: `${number[1]}\\` });
  return guards;
}

/** The marker of the item after one with `marker`: the next number, an unchecked box. */
export function nextMarker(marker: string): string {
  return marker
    .replace(orderedMarker, (_, number: string, delimiter: string) => `${Number(number) + 1}${delimiter}`)
    .replace(/\[[xX]\]/, "[ ]");
}

/**
 * The source after `from` up to the marker of the last item after `index` in an ordered
 * list, with those items numbered on from `number`, as the editor's list continuation
 * numbers them. Undefined when there is nothing to renumber.
 */
export function renumberedTail(
  source: string, list: SourceNode, index: number, number: number, from: number,
): { end: number; text: string } | undefined {
  if (list.ordered !== true) return undefined;
  let text = "";
  let end = from;
  let next = number;
  for (const item of (list.children ?? []).slice(index + 1)) {
    const marker = orderedMarker.exec(source.slice(startOf(item), startOf(item) + 10));
    if (!marker || String(next).length > 9) return undefined;
    text += source.slice(end, startOf(item)) + String(next);
    end = startOf(item) + marker[1].length;
    next += 1;
  }
  return end > from && text !== source.slice(from, end) ? { end, text } : undefined;
}
