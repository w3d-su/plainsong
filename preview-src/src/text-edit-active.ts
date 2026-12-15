// Preview text editing (docs/preview-text-editing-design.md §2.2, §2.10): the block the
// editing session has. It has text, or it is a block in the page without text, which
// Return started or whose last character was deleted.

import type { BlockKey } from "./text-edit-dom";
import type { BlockTextModel } from "./text-edit-plan";
import type { PendingBlock } from "./text-edit-structure";
import type { Pending } from "./text-edit-view";

/** The block as a composition found it. */
export interface Composition {
  /** The block's own text as shown, and its pending whitespace. */
  from: string;
  pending: Pending | undefined;
  /** Its islands and nested blocks, which a composition must leave alone. */
  islands: string;
  /** Its children, put back before the composition is read or when it cannot be kept. */
  restoreChildren: () => void;
  caret: number | undefined;
  /** `compositionend` has come, and the composition is read before anything else. */
  ended: boolean;
}

export interface ActiveText {
  kind: "text";
  block: HTMLElement;
  model: BlockTextModel;
  /** Whitespace that is in the DOM only (§2.4). */
  pending: Pending | undefined;
  /** Shift-Return at the end of the text: the caret's place there and the run it was in.
   * The break waits in the DOM for the text typed after it (§2.10). */
  waitingBreak: { caret: number; run: number | undefined } | undefined;
  composition: Composition | undefined;
}

export interface ActiveEmpty {
  kind: "empty";
  /** The editable element, without text. */
  block: HTMLElement;
  /** What its first text writes. */
  plan: PendingBlock;
  /** The element it adds to the page, which the source does not have: the block or its
   * item. Undefined when the source has the block's marker and the render shows it empty. */
  shell: HTMLElement | undefined;
  /** The key of the element a render has for it, when the source has its marker. */
  key: BlockKey | undefined;
  composition: Composition | undefined;
}

export type ActiveBlock = ActiveText | ActiveEmpty;

/** A change of the block's own text: the range it replaces and what replaces it. */
export interface TextChange {
  start: number;
  end: number;
  text: string;
}

/** UTF-16 range of the document and its replacement. */
export interface SourceEdit {
  offset: number;
  length: number;
  replacement: string;
  /** For a block written before the source at `offset`: where in `replacement` that source
   * goes on (text-edit-structure.ts). */
  rest?: number;
}

export function textState(block: HTMLElement, model: BlockTextModel): ActiveText {
  return { kind: "text", block, model, pending: undefined, waitingBreak: undefined, composition: undefined };
}
