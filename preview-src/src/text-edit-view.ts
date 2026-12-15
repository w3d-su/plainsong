// Preview text editing (docs/preview-text-editing-design.md §2.4, §2.5): the text of the
// block being edited as the page shows it, the caret in it, and the changes the session
// makes to it.

import { type DomTextPiece, domIslands, domOwnTextPieces, isInOwnText } from "./text-edit-dom";
import { isPageOnly } from "./text-edit-guard";
import type { TextChange } from "./text-edit-active";
import { type BlockTextModel, commonPrefix, commonSuffix } from "./text-edit-plan";

const noBreakSpace = "\u{a0}";

/** Whitespace that is in the DOM only (§2.4): its place in the block's own text. */
export interface Pending {
  offset: number;
  length: number;
}

/** Where text inserted between two text nodes goes: into the one before or the one after. */
export type Side = "before" | "after";

export function ownText(block: Element): string {
  return domOwnTextPieces(block).map((piece) => piece.node.data.slice(piece.from, piece.to)).join("");
}

/** A trailing space collapses in HTML, so pending whitespace is shown as no-break spaces. */
export function withPending(text: string, pending: Pending | undefined): string {
  if (!pending) return text;
  const end = pending.offset + pending.length;
  return text.slice(0, pending.offset) + noBreakSpace.repeat(pending.length) + text.slice(end);
}

/** The block's text as the source has it, with pending whitespace put in as no-break
 * spaces. */
export function insertPending(text: string, pending: Pending | undefined): string {
  return pending ? text.slice(0, pending.offset) + noBreakSpace.repeat(pending.length) + text.slice(pending.offset) : text;
}

/** The block's text as the user sees it, with pending whitespace as ordinary spaces. */
export function spacedPending(text: string, pending: Pending | undefined): string {
  if (!pending) return text;
  const end = pending.offset + pending.length;
  return text.slice(0, pending.offset) + text.slice(pending.offset, end).replaceAll(noBreakSpace, " ") + text.slice(end);
}

export function selectionRange(): AbstractRange | undefined {
  const selection = document.getSelection();
  return selection && selection.rangeCount > 0 ? selection.getRangeAt(0) : undefined;
}

/** The place of a DOM position in the block's own text, or undefined when the position is
 * in an island or a nested block. A position between text nodes counts the text before it. */
export function ownOffset(block: Element, container: Node, offset: number): number | undefined {
  if (!isInOwnText(block, container)) return undefined;
  const pieces = domOwnTextPieces(block);
  const piece = pieces.find((candidate) => candidate.node === container);
  if (piece) return piece.textStart + Math.min(Math.max(offset, piece.from), piece.to) - piece.from;
  const before = document.createRange();
  before.selectNodeContents(block);
  before.setEnd(container, offset);
  let length = 0;
  for (const candidate of pieces) {
    if (before.comparePoint(candidate.node, candidate.to) > 0) break;
    length = pieceEnd(candidate);
  }
  return length;
}

export function caretOffset(block: Element): number | undefined {
  const selection = document.getSelection();
  return selection?.focusNode ? ownOffset(block, selection.focusNode, selection.focusOffset) : undefined;
}

/** Whether a range holds an island or a nested block. A change of the block's own text
 * would leave it where it is. The task checkbox holds no text. */
export function rangeHoldsIsland(block: Element, range: AbstractRange): boolean {
  if (range.collapsed) return false;
  const live = document.createRange();
  try {
    live.setStart(range.startContainer, range.startOffset);
    live.setEnd(range.endContainer, range.endOffset);
  } catch {
    return true;
  }
  return domIslands(block).some((island) =>
    !island.matches('input[data-task-checkbox="true"]') && !isPageOnly(island) && live.intersectsNode(island));
}

/** What a composition must leave alone: the block's islands and nested blocks. A diagram
 * in a nested block finishes rendering on its own, and no text can be typed in it. The
 * line break that keeps an empty block one line high is not one: WebKit removes it when
 * text is composed there. */
export function islandsSignature(block: Element): string {
  return domIslands(block).filter((island) => !isPageOnly(island)).map(islandSignature).join("\u{0}");
}

function islandSignature(island: Element): string {
  if (island.classList.contains("mermaid-rendered")) return "diagram";
  if (!island.hasAttribute("data-line") && !island.querySelector("[data-line], .mermaid-rendered")) return island.outerHTML;
  const copy = island.cloneNode(true) as Element;
  for (const lined of [copy, ...copy.querySelectorAll("[data-line]")]) lined.removeAttribute("data-line");
  for (const diagram of Array.from(copy.querySelectorAll(".mermaid-rendered"))) diagram.replaceWith("diagram");
  return copy.outerHTML;
}

/**
 * Makes the block's own text `text` by changing the text nodes that differ. The change
 * ends at or before `bound` in `text` (the caret, after an edit), which decides where a
 * change of repeated characters is. Text inserted where two text nodes meet goes into the
 * one `side` names, or else the one the caret is in. Returns the node it went into.
 */
export function show(block: Element, text: string, bound: number, side?: Side): Text | undefined {
  const pieces = domOwnTextPieces(block);
  const current = pieces.map((piece) => piece.node.data.slice(piece.from, piece.to)).join("");
  if (current === text) return undefined;
  const suffix = Math.min(commonSuffix(current, text), Math.max(0, text.length - bound));
  const prefix = Math.min(commonPrefix(current, text), current.length - suffix, text.length - suffix);
  const removedEnd = current.length - suffix;
  const inserted = text.slice(prefix, text.length - suffix);
  const home = inserted === "" ? undefined : homePiece(pieces, prefix, side);
  // From the last piece back, so that offsets in earlier nodes stay valid.
  for (const piece of [...pieces].reverse()) {
    const from = Math.max(prefix, piece.textStart);
    const to = Math.min(removedEnd, pieceEnd(piece));
    const insertion = piece === home ? inserted : "";
    if (to <= from && insertion === "") continue;
    const at = piece.from + from - piece.textStart;
    piece.node.replaceData(Math.min(at, piece.node.data.length), Math.max(0, to - from), insertion);
  }
  return home?.node;
}

/** Puts the caret at `caret` in the block's own text: in `prefer` when it is there, or else
 * in the node the caret is in. */
export function placeCaret(block: Element, caret: number, prefer?: Text): void {
  const selection = document.getSelection();
  const target = pointAt(block, caret, prefer);
  if (selection && target) selection.collapse(target.node, target.offset);
}

/** The DOM position of `caret` in the block's own text: in `prefer` when it is there, or
 * else in the node the caret is in. */
export function pointAt(block: Element, caret: number, prefer?: Text): { node: Text; offset: number } | undefined {
  const holding = domOwnTextPieces(block).filter((piece) => piece.textStart <= caret && caret <= pieceEnd(piece));
  const focus = document.getSelection()?.focusNode;
  const target = holding.find((piece) => piece.node === prefer) ?? holding.find((piece) => piece.node === focus) ?? holding[0];
  return target && { node: target.node, offset: target.from + caret - target.textStart };
}

function homePiece(pieces: DomTextPiece[], at: number, side: Side | undefined): DomTextPiece | undefined {
  const touching = pieces.filter((piece) => piece.textStart <= at && at <= pieceEnd(piece));
  const before = touching.find((piece) => piece.textStart < at);
  const after = touching.find((piece) => pieceEnd(piece) > at);
  if (side === "before") return before ?? after;
  if (side === "after") return after ?? before;
  const focus = document.getSelection()?.focusNode;
  return touching.find((piece) => piece.node === focus) ?? touching[0] ?? pieces[pieces.length - 1];
}

function pieceEnd(piece: DomTextPiece): number {
  return piece.textStart + piece.to - piece.from;
}

/** The run of the text node the caret is in, which decides between the two sides of a
 * formatting boundary. A text node starts where its run does: typing and pending
 * whitespace are at the caret, after that start. */
export function preferredRun(block: Element, model: BlockTextModel): number | undefined {
  const focus = document.getSelection()?.focusNode;
  const piece = domOwnTextPieces(block).find((candidate) => candidate.node === focus);
  if (!piece) return undefined;
  const index = model.runs.findIndex((run) => run.textStart <= piece.textStart && piece.textStart < run.textEnd);
  return index < 0 ? undefined : index;
}

/** The text node of run `run` of `model` that holds `caret`, where the caret goes after a
 * plan that names the run. */
export function nodeOfRun(block: Element, model: BlockTextModel, run: number | undefined, caret: number): Text | undefined {
  const target = run === undefined ? undefined : model.runs[run];
  if (!target) return undefined;
  return domOwnTextPieces(block).find((piece) =>
    piece.textStart >= target.textStart && piece.textStart <= caret && caret <= pieceEnd(piece))?.node;
}

/** The side of a formatting boundary the planned edit inserted its text on: the text node
 * before it when the run it went into starts before it. The page puts it there too. */
export function insertionSide(before: string, model: BlockTextModel, caret: number): Side | undefined {
  const after = model.text;
  const suffix = Math.min(commonSuffix(before, after), Math.max(0, after.length - caret));
  const start = Math.min(commonPrefix(before, after), before.length - suffix, after.length - suffix);
  const end = after.length - suffix;
  if (end === start) return undefined;
  const run = model.runs.find((candidate) => candidate.textStart <= start && end <= candidate.textEnd);
  return run && (run.textStart < start ? "before" : "after");
}

/** The change a composition made of the block's text `from`, which is `after` now, reaching
 * at least to `caret`. WebKit turns a space beside the composed text into a no-break space,
 * or one back, which is no change of the text. Undefined when nothing changed. */
export function composedChange(from: string, after: string, caret: number): TextChange | undefined {
  const [loose, looseAfter] = [from, after].map((text) => text.replaceAll(noBreakSpace, " "));
  if (loose === looseAfter) return undefined;
  const suffix = Math.min(commonSuffix(loose, looseAfter), Math.max(0, after.length - caret));
  const start = Math.min(commonPrefix(loose, looseAfter), from.length - suffix, after.length - suffix);
  return { start, end: from.length - suffix, text: after.slice(start, after.length - suffix) };
}

/** Puts back each space or no-break space of `from` that WebKit changed beside the text a
 * composition wrote, which `change` places, in the text node it is in. The caret stays. */
export function restoreSpaces(block: Element, from: string, change: TextChange): void {
  const selection = getSelection();
  const [node, offset] = [selection?.focusNode, selection?.focusOffset];
  const written = { start: change.start, end: change.start + change.text.length };
  const isSpace = (character: string | undefined) => character === " " || character === noBreakSpace;
  for (const piece of domOwnTextPieces(block)) {
    for (let index = piece.from; index < piece.to; index += 1) {
      const at = piece.textStart + index - piece.from;
      if (at >= written.start && at < written.end) continue;
      const was = from[at < written.start ? at : at - written.end + change.end];
      const now = piece.node.data[index];
      if (was !== now && isSpace(was) && isSpace(now)) piece.node.replaceData(index, 1, was);
    }
  }
  if (selection && node && offset !== undefined && selection.focusOffset !== offset) selection.collapse(node, offset);
}

/** The place of `change`, made in the block's text `before`, in its text `after`, or
 * undefined when the text it was in changed. */
export function movedChange(change: TextChange, before: string, after: string): TextChange | undefined {
  if (before === after) return change;
  const prefix = commonPrefix(before, after);
  const suffix = Math.min(commonSuffix(before, after), Math.min(before.length, after.length) - prefix);
  const move = (offset: number) => {
    if (offset <= prefix) return offset;
    return offset >= before.length - suffix ? offset + after.length - before.length : undefined;
  };
  const start = move(change.start);
  const end = move(change.end);
  return start === undefined || end === undefined ? undefined : { start, end, text: change.text };
}
