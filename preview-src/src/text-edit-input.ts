// Preview text editing (docs/preview-text-editing-design.md §2.2, §2.3): the change of the
// edited block's own text that a `beforeinput` asks for. The session plans it as a source
// edit, or refuses it.

import type { TextChange } from "./text-edit-active";
import { ownOffset, rangeHoldsIsland, selectionRange } from "./text-edit-view";

const insertions = new Set(["insertText", "insertReplacementText", "insertFromPaste", "insertFromYank"]);
// Everything else is refused: formatting is not a text edit, and history belongs to the
// editor's undo stack. Return and Shift-Return are the structure keys'.
const deletions = /^delete(Content|Word|SoftLine|HardLine|EntireSoftLine|ByCut)/;
// A composition's own input, which WebKit applies whatever the page does.
const compositionInputs = new Set(["insertCompositionText", "deleteCompositionText", "insertFromComposition", "deleteByComposition"]);

export function isInsertion(event: InputEvent): boolean {
  return insertions.has(event.inputType);
}

export function isCompositionInput(event: InputEvent): boolean {
  return compositionInputs.has(event.inputType);
}

/** The change of `block`'s own text the input asks for, in the page as it is. Undefined when
 * the input is no text edit, or its range is not in the block's own text. */
export function changeFor(event: InputEvent, block: Element): TextChange | undefined {
  const inserts = isInsertion(event);
  if (!inserts && !deletions.test(event.inputType)) return undefined;
  const range = event.getTargetRanges?.()[0] ?? selectionRange();
  if (!range || rangeHoldsIsland(block, range)) return undefined;
  const start = ownOffset(block, range.startContainer, range.startOffset);
  const end = ownOffset(block, range.endContainer, range.endOffset);
  if (start === undefined || end === undefined || end < start) return undefined;
  if (!inserts) return end > start ? { start, end, text: "" } : undefined;
  const text = insertedText(event);
  // An unreadable or non-text paste must leave even a nonempty selection intact.
  if (text === "" && (end === start || event.inputType === "insertFromPaste")) return undefined;
  return { start, end, text };
}

/** The text an input inserts. A line ending or a tab would be structure: pasted lines
 * become one. */
export function insertedText(event: InputEvent): string {
  const data = event.data || event.dataTransfer?.getData("text/plain") || "";
  return data.replace(/[\t\n\r]+/g, " ");
}
