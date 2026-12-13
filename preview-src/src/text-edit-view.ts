// Preview text editing (docs/preview-text-editing-design.md §2.4, §2.5): the text of the
// block being edited as the page shows it, the caret in it, and the changes the session
// makes to it.

import { type DomTextPiece, domIslands, domOwnTextPieces, isInOwnText } from "./text-edit-dom";
import { commonPrefix, commonSuffix } from "./text-edit-plan";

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
  return domIslands(block).some((island) => !island.matches('input[data-task-checkbox="true"]') && live.intersectsNode(island));
}

/** What a composition must leave alone: the block's islands and nested blocks. A diagram
 * in a nested block finishes rendering on its own, and no text can be typed in it. Their
 * lines are not part of it: a render during the composition moves them (text-edit-guard.ts). */
export function islandsSignature(block: Element): string {
  return domIslands(block).map(islandSignature).join("\u{0}");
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
  const holding = domOwnTextPieces(block).filter((piece) => piece.textStart <= caret && caret <= pieceEnd(piece));
  const focus = selection?.focusNode;
  const target = holding.find((piece) => piece.node === prefer) ?? holding.find((piece) => piece.node === focus) ?? holding[0];
  if (selection && target) selection.collapse(target.node, target.from + caret - target.textStart);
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
