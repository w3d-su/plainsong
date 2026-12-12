// Preview text editing (docs/preview-text-editing-design.md §2.2, §2.5, §2.6): the editing
// session. One block is editable at a time. A change is planned as a source edit
// (text-edit-plan.ts), sent to Swift as part of a chain, and shown at once; the render that
// follows leaves the block alone. Return, Shift-Return and Backspace, which change the
// blocks, are text-edit-structure-keys.ts's.

import type { RenderPayload, TextEditUndoStep } from "./bridge";
import { previewLineBreaks } from "./line-breaks";
import { type ActiveBlock, type ActiveText, type SourceEdit, type TextChange, textState } from "./text-edit-active";
import { type ChainHost, SourceChain } from "./text-edit-chain";
import { type BlockKey, blockForKey, blockKey, editableBlockFor } from "./text-edit-dom";
import { textEditGuard } from "./text-edit-guard";
import { commonPrefix, commonSuffix, modelForBlock, planTextEdit } from "./text-edit-plan";
import type { EditScope } from "./text-edit-source";
import { caretInEmptyBlock, removeElement, removePageOnlyBreaks } from "./text-edit-structure-dom";
import { type StructureSession, StructureKeys } from "./text-edit-structure-keys";
import {
  type Side,
  caretOffset,
  insertPending,
  insertionSide,
  islandsSignature,
  movedChange,
  ownOffset,
  ownText,
  placeCaret,
  preferredRun,
  rangeHoldsIsland,
  selectionRange,
  show,
  spacedPending,
  withPending,
} from "./text-edit-view";

export interface TextEditHost extends ChainHost {
  root: HTMLElement;
}

const insertions = new Set(["insertText", "insertReplacementText", "insertFromPaste", "insertFromYank"]);
// Everything else is refused: formatting is not a text edit, and history belongs to the
// editor's undo stack. Return and Shift-Return are the structure keys'.
const deletions = /^delete(Content|Word|SoftLine|HardLine|EntireSoftLine|ByCut)/;
// A composition's own input, which WebKit applies whatever the page does.
const compositionInputs = new Set(["insertCompositionText", "deleteCompositionText", "insertFromComposition", "deleteByComposition"]);
/** The `id` the edited block and its rendered element share during a patch. */
const pairingID = "plainsong-text-edit-block";
const taskCheckbox = ':scope > input[data-task-checkbox="true"]';

export class TextEditSession implements StructureSession {
  private enabled = false;
  private readonly source: SourceChain;
  private active: ActiveBlock | undefined;
  private rendersOwnEdit = false;
  private compositionTimer: ReturnType<typeof setTimeout> | undefined;
  private readonly structure: StructureKeys;

  constructor(private readonly host: TextEditHost) {
    this.source = new SourceChain(host);
    this.structure = new StructureKeys(this);
    const root = host.root;
    root.addEventListener("mousedown", (event) => this.pointerDown(event), true);
    root.addEventListener("beforeinput", (event) => this.beforeInput(event as InputEvent));
    root.addEventListener("compositionstart", () => this.compositionStart());
    root.addEventListener("compositionend", () => this.compositionEnd());
    root.addEventListener("keydown", (event) => this.keyDown(event));
    root.addEventListener("focusout", (event) => {
      const active = this.active;
      // The focus may leave from a link or checkbox in the block.
      if (!active || !(event.target instanceof Node) || !active.block.contains(event.target)) return;
      if (event.relatedTarget instanceof Node && active.block.contains(event.relatedTarget)) return;
      this.end();
    });
  }

  get root(): HTMLElement {
    return this.host.root;
  }

  current(): ActiveBlock | undefined {
    return this.active;
  }

  setEnabled(enabled: boolean): void {
    this.enabled = enabled;
    if (!enabled) this.end();
  }

  /** A render of an edit the page has since built on: it is not shown. */
  isSuperseded(payload: RenderPayload): boolean {
    return this.source.isSuperseded(payload);
  }

  /** Before a render is patched. A render of the chain's last edit keeps the session, and
   * the patch skips its block. Any other render ends the session first, and so does one
   * that shows soft line breaks another way: the block would keep the old way, and its
   * nested blocks with it, while the rest of the page changes. */
  willRender(payload: RenderPayload): void {
    this.rendersOwnEdit = this.source.isOwn(payload);
    if (!this.rendersOwnEdit || previewLineBreaks(payload.lineBreaks) !== this.source.lineBreaks) this.end();
  }

  /**
   * Before `next`, the render or the changed part of it, is patched into the page. The
   * patch pairs elements by `id` before position, and a heading's `id` changes with its
   * text, so the edited block and the element the render has for it get one `id`. The
   * block also takes that element's attributes, which the patch does not give it.
   */
  willPatch(next: Element): void {
    const active = this.active;
    const key = active?.kind === "text" ? active.model.key : active?.key;
    const rendered = key && blockForKey(next, key);
    if (!active || !rendered) return;
    const block = active.block;
    for (const name of block.getAttributeNames()) {
      if (name !== "contenteditable" && !rendered.hasAttribute(name)) block.removeAttribute(name);
    }
    for (const name of rendered.getAttributeNames()) block.setAttribute(name, rendered.getAttribute(name) ?? "");
    if (!rendered.id) {
      rendered.id = pairingID;
      block.id = pairingID;
    }
    // The box of an item Return made can be toggled once a render gives the item its line.
    const box = block.querySelector<HTMLInputElement>(taskCheckbox);
    if (box?.disabled && rendered.querySelector(taskCheckbox)) box.disabled = false;
  }

  /** After the render is patched. A render that was not the chain's starts a new chain. */
  didRender(payload: RenderPayload): void {
    this.source.patched(payload, this.rendersOwnEdit);
    const active = this.active;
    if (active?.block.id === pairingID) active.block.removeAttribute("id");
    // The patch replaced the block after all (the segment patch replaces an element whose
    // tag changed, and the block with it): there is nothing left to edit.
    if (active && !this.host.root.contains(active.block)) this.end();
    this.structure.didRender();
  }

  /** The render could not be shown, so the page shows another source than the document's. */
  renderFailed(): void {
    this.end();
    this.source.stop();
  }

  private pointerDown(event: MouseEvent): void {
    if (!this.enabled || event.button !== 0 || !(event.target instanceof Node)) return;
    const element = event.target instanceof Element ? event.target : event.target.parentElement;
    // A link opens and a checkbox toggles, as before.
    if (element?.closest("a[href], input, button, summary")) return;
    if (this.structure.pointerDown(event.target)) {
      event.preventDefault();
      return;
    }
    const active = this.active;
    const block = editableBlockFor(this.host.root, event.target);
    // An empty block in the page only has no line, and is no block of the render's.
    if ((block && block === active?.block) || (active?.kind === "empty" && active.block.contains(event.target))) {
      // Before the press moves the caret.
      this.readComposition();
      return;
    }
    this.end();
    // The browser places the caret where the pointer went down.
    const state = block instanceof HTMLElement ? this.begin(block) : undefined;
    if (state) this.activate(state);
  }

  /** The editing state of `block` when its text maps to the source. */
  private begin(block: HTMLElement): ActiveText | undefined {
    const shown = blockKey(this.host.root, block);
    const key = shown && this.source.sourceKey(shown);
    const text = ownText(block);
    const scope = key && text !== "" ? this.source.scope(key) : undefined;
    const model = scope && key && modelForBlock(scope, key, text);
    return model ? textState(block, model) : undefined;
  }

  activate(next: ActiveBlock, caret?: number, prefer?: Text): void {
    next.block.setAttribute("contenteditable", "plaintext-only");
    textEditGuard.block = next.block;
    this.active = next;
    if (caret === undefined) return;
    next.block.focus();
    if (next.kind === "empty") caretInEmptyBlock(next.block);
    else placeCaret(next.block, caret, prefer);
  }

  leave(): void {
    const active = this.active;
    if (!active) return;
    this.active = undefined;
    textEditGuard.block = undefined;
    active.block.removeAttribute("contenteditable");
  }

  continueAtEnd(block: HTMLElement | undefined): void {
    this.end();
    const state = block && this.begin(block);
    if (state) this.activate(state, state.model.text.length);
  }

  neighbourScope(key: BlockKey): EditScope | undefined {
    return this.source.scope(key, 1);
  }

  send(edit: SourceEdit, undoStep?: TextEditUndoStep): void {
    this.source.send(edit, undoStep);
  }

  /** Ends the session. The block shows its source again: pending whitespace goes, and so
   * does marked text the input method has not committed. What the page has that the
   * source does not goes too: an empty block that is in the page only, and a break that
   * waits for text. */
  end(): void {
    if (this.active) this.readComposition();
    this.structure.clear();
    const active = this.active;
    if (!active) return;
    this.leave();
    const block = active.block;
    const composition = active.composition;
    if (composition) block.replaceChildren(...composition.children);
    if (active.kind === "empty" && active.shell) {
      removeElement(active.shell);
    } else {
      removePageOnlyBreaks(block);
      const pending = composition ? composition.pending : active.kind === "text" ? active.pending : undefined;
      if (active.kind === "text" && pending) show(block, active.model.text, pending.offset);
    }
    if (document.activeElement === block) block.blur();
  }

  private keyDown(event: KeyboardEvent): void {
    const active = this.active;
    // A key in a composition is the input method's.
    if (!active || event.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape") {
      this.end();
      return;
    }
    if (event.target instanceof Node && active.block.contains(event.target) && this.structure.keyDown(event)) event.preventDefault();
  }

  private beforeInput(event: InputEvent): void {
    const active = this.active;
    if (!active || !(event.target instanceof Node) || !active.block.contains(event.target)) return;
    // A composition cannot be cancelled. WebKit applies it, and `compositionEnd` reads it.
    if (event.isComposing || compositionInputs.has(event.inputType) || active.composition?.ended === false) return;
    event.preventDefault();
    // Return and Shift-Return that are not keys: from the input method or the menu.
    if (event.inputType === "insertParagraph" || event.inputType === "insertLineBreak") {
      this.structure.lineKey(event.inputType === "insertParagraph" ? "return" : "break");
      return;
    }
    if (active.kind === "empty") {
      this.emptyInput(event);
      return;
    }
    // The input's range is in the page as it is, with an ended composition that has not
    // been read: read it, then find the change's place in what the page shows then.
    const shown = ownText(active.block);
    const change = this.changeFor(event, active);
    this.readComposition();
    const moved = change && movedChange(change, shown, ownText(active.block));
    if (moved) this.apply(active, moved);
  }

  /** Input in an empty block: its first text, or Backspace that removes it. */
  private emptyInput(event: InputEvent): void {
    const text = insertions.has(event.inputType) ? insertedText(event) : "";
    this.readComposition();
    const active = this.active;
    if (active?.kind === "empty") {
      if (text !== "") this.structure.fill(active, text);
      else if (event.inputType === "deleteContentBackward") this.structure.dropEmpty(active);
      return;
    }
    // The composition wrote the block: the text goes after it.
    const caret = active && text !== "" ? caretOffset(active.block) : undefined;
    if (active && caret !== undefined) this.apply(active, { start: caret, end: caret, text });
  }

  private changeFor(event: InputEvent, active: ActiveText): TextChange | undefined {
    const inserts = insertions.has(event.inputType);
    if (!inserts && !deletions.test(event.inputType)) return undefined;
    const range = event.getTargetRanges?.()[0] ?? selectionRange();
    if (!range || rangeHoldsIsland(active.block, range)) return undefined;
    const start = ownOffset(active.block, range.startContainer, range.startOffset);
    const end = ownOffset(active.block, range.endContainer, range.endOffset);
    if (start === undefined || end === undefined || end < start) return undefined;
    if (!inserts) return end > start ? { start, end, text: "" } : undefined;
    const text = insertedText(event);
    return text === "" && end === start ? undefined : { start, end, text };
  }

  private compositionStart(): void {
    if (!this.active) return;
    this.readComposition();
    // Reading it can have written an empty block.
    const active = this.active;
    if (!active) return;
    const block = active.block;
    active.composition = {
      from: ownText(block),
      pending: active.kind === "text" ? active.pending : undefined,
      islands: islandsSignature(block),
      children: Array.from(block.childNodes, (node) => node.cloneNode(true)),
      caret: caretOffset(block),
      ended: false,
    };
  }

  private compositionEnd(): void {
    const composition = this.active?.composition;
    if (!composition) return;
    composition.ended = true;
    // WebKit finishes the commit after this event. Input, a new composition or the end of
    // the session that comes first reads it then.
    clearTimeout(this.compositionTimer);
    this.compositionTimer = setTimeout(() => this.readComposition(), 0);
  }

  /** Reads a composition that has ended. The page shows its change already: the change is
   * taken back and applied as typing would be, or refused. True when there was one. */
  readComposition(): boolean {
    const active = this.active;
    const composition = active?.composition;
    if (!active || !composition?.ended) return false;
    clearTimeout(this.compositionTimer);
    active.composition = undefined;
    const block = active.block;
    const from = composition.from;
    const after = ownText(block);
    const intact = islandsSignature(block) === composition.islands;
    if (active.kind === "empty") {
      // The composed text is the block's first: the block is written with it.
      block.replaceChildren(...composition.children);
      if (intact && after !== "") this.structure.fill(active, after.replace(/[\t\n\r]+/g, " "));
      else caretInEmptyBlock(block);
      return true;
    }
    if (intact && after === from) return true;
    const caret = caretOffset(block) ?? after.length;
    const suffix = Math.min(commonSuffix(from, after), Math.max(0, after.length - caret));
    const start = Math.min(commonPrefix(from, after), from.length - suffix, after.length - suffix);
    const end = from.length - suffix;
    if (intact && end === start) {
      // Typed text: the caret stays in the text node WebKit put it in, which decides
      // between the two sides of a formatting boundary, as for typing.
      show(block, from, end);
    } else {
      // Marked text in an island or a nested block, or one that replaced one, is refused.
      // Text it replaced goes back to the text nodes it was in.
      block.replaceChildren(...composition.children);
      active.pending = composition.pending;
      placeCaret(block, start);
      if (!intact) return true;
    }
    this.apply(active, { start, end, text: after.slice(start, after.length - suffix) });
    return true;
  }

  /** Applies a change of the text the block shows, pending whitespace as spaces. A refused
   * change leaves the page as it was. */
  private apply(active: ActiveText, change: TextChange): boolean {
    if (this.structure.typeAfterBreak(active, change)) return true;
    const pending = active.pending;
    const { start, end } = this.settlePending(active, change);
    const shown = this.text(active);
    if (this.commit(active, shown.slice(0, start) + change.text + shown.slice(end), start + change.text.length)) return true;
    if (pending && active.pending !== pending) {
      show(active.block, insertPending(active.model.text, pending), pending.offset + pending.length, "before");
      active.pending = pending;
    }
    return false;
  }

  /** Drops the pending whitespace after a change that does not continue it: all of it when
   * the caret has left it, and what follows the caret when the caret is in it. Returns the
   * change's place in the text then shown. */
  private settlePending(active: ActiveText, change: TextChange): TextChange {
    const pending = active.pending;
    if (!pending) return change;
    const pendingEnd = pending.offset + pending.length;
    if (change.start <= pendingEnd && change.end >= pendingEnd) return change;
    const kept = change.start > pending.offset && change.start < pendingEnd ? change.start - pending.offset : 0;
    const dropFrom = pending.offset + kept;
    active.pending = kept > 0 ? { offset: pending.offset, length: kept } : undefined;
    show(active.block, insertPending(active.model.text, active.pending), dropFrom);
    const place = (offset: number) => (offset >= pendingEnd ? offset - (pendingEnd - dropFrom) : Math.min(offset, dropFrom));
    return { start: place(change.start), end: place(change.end), text: change.text };
  }

  /** The block's text as the user sees it, with pending whitespace as ordinary spaces. */
  private text(active: ActiveText): string {
    return spacedPending(ownText(active.block), active.pending);
  }

  /** Plans the change of the block's text to `target`, sends its source edit, and shows
   * it. False when no source edit shows that text. */
  private commit(active: ActiveText, target: string, caret: number): boolean {
    if (!this.source.started) return false;
    // The block's last character: the block is left without text.
    if (target === "") return this.structure.removeText(active);
    if (target === active.model.text) {
      // Pending whitespace was deleted: the source shows the text already.
      if (!active.pending) return false;
      active.pending = undefined;
      show(active.block, target, caret);
      placeCaret(active.block, caret);
      return true;
    }
    const plan = planTextEdit(active.model, target, caret, preferredRun(active.block, active.model));
    if (plan.kind === "rejected") return false;
    let side: Side | undefined;
    if (plan.kind === "edit") {
      this.send(plan);
      side = insertionSide(active.model.text, plan.model, caret - plan.pending);
      active.model = plan.model;
    }
    active.pending = plan.pending > 0 ? { offset: caret - plan.pending, length: plan.pending } : undefined;
    placeCaret(active.block, caret, show(active.block, withPending(target, active.pending), caret, side));
    return true;
  }
}

/** The text an input inserts. A line ending or a tab would be structure: pasted lines
 * become one. */
function insertedText(event: InputEvent): string {
  const data = event.data ?? event.dataTransfer?.getData("text/plain") ?? "";
  return data.replace(/[\t\n\r]+/g, " ");
}
