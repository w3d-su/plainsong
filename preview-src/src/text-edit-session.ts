// Preview text editing (docs/preview-text-editing-design.md §2.2, §2.5, §2.6): the editing
// session. One block is editable at a time. A change is planned as a source edit
// (text-edit-plan.ts), sent to Swift as part of a chain, and shown at once; the render that
// follows leaves the block alone.

import type { PreviewFileKind, RenderPayload, TextEditedPayload } from "./bridge";
import { blockForKey, blockKey, domOwnTextPieces, editableBlockFor } from "./text-edit-dom";
import { textEditGuard } from "./text-edit-guard";
import { type BlockTextModel, modelForBlock, planTextEdit } from "./text-edit-plan";
import { type SourceRegion, scopeForBlock } from "./text-edit-source";

export interface TextEditHost {
  root: HTMLElement;
  /** The rendered segment of `source` that has `line`, when there is one. */
  region(source: string, line: number): SourceRegion | undefined;
  post(payload: TextEditedPayload): void;
}

/** The edits sent since the last render that showed a change the preview did not make. */
interface Chain {
  renderID: number;
  version: number;
  posted: number;
}

interface ActiveBlock {
  block: HTMLElement;
  model: BlockTextModel;
  /** Whitespace that is in the DOM only (§2.4): its place in the block's own text. */
  pending: { offset: number; length: number } | undefined;
  /** The block's text when a composition started. */
  composingFrom: string | undefined;
}

interface TextChange {
  start: number;
  end: number;
  text: string;
}

const insertions = new Set(["insertText", "insertReplacementText", "insertFromPaste", "insertFromYank"]);
// Everything else is refused: Return and formatting are not text edits, and history
// belongs to the editor's undo stack.
const deletions = /^delete(Content|Word|SoftLine|HardLine|EntireSoftLine|ByCut)/;
const compositionInput = /Composition/;
/** The `id` the edited block and its rendered element share during a patch. */
const pairingID = "plainsong-text-edit-block";
const noBreakSpace = "\u00A0";

export class TextEditSession {
  private enabled = false;
  private chain: Chain | undefined;
  /** The document's source as the preview believes it is: the chain's render and edits. */
  private shadow = "";
  private fileKind: PreviewFileKind = "md";
  private active: ActiveBlock | undefined;
  private rendersOwnEdit = false;

  constructor(private readonly host: TextEditHost) {
    const root = host.root;
    root.addEventListener("mousedown", (event) => this.pointerDown(event), true);
    root.addEventListener("beforeinput", (event) => this.beforeInput(event as InputEvent));
    root.addEventListener("compositionstart", () => this.compositionStart());
    root.addEventListener("compositionend", () => this.compositionEnd());
    root.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && this.active) this.end();
    });
    root.addEventListener("focusout", (event) => {
      const active = this.active;
      if (!active || event.target !== active.block) return;
      if (event.relatedTarget instanceof Node && active.block.contains(event.relatedTarget)) return;
      this.end();
    });
  }

  setEnabled(enabled: boolean): void {
    this.enabled = enabled;
    if (!enabled) this.end();
  }

  /** A render of an edit the page has since built on. The page already shows more than
   * it, and the render of the chain's last edit follows, so it is not shown: patching it
   * would take other blocks back to an earlier text. */
  isSuperseded(payload: RenderPayload): boolean {
    const chain = this.chain;
    const name = payload.textEdit;
    return !!chain && !!name && payload.fileKind === this.fileKind
      && name.renderID === chain.renderID && name.sequence < chain.posted;
  }

  /** Before a render is patched. A render of the chain's last edit keeps the session, and
   * the patch skips its block. Any other render ends the session first. */
  willRender(payload: RenderPayload): void {
    this.rendersOwnEdit = this.isOwn(payload);
    if (!this.rendersOwnEdit) this.end();
  }

  /**
   * Before `next`, the render or the changed part of it, is patched into the page. The
   * patch pairs elements by `id` before position, and a heading's `id` changes with its
   * text, so the edited block and the element the render has for it get one `id`. The
   * block also takes that element's attributes, which the patch does not give it.
   */
  willPatch(next: Element): void {
    const active = this.active;
    const rendered = active && blockForKey(next, active.model.key);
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
  }

  /** After the render is patched. A render that was not the chain's starts a new chain. */
  didRender(payload: RenderPayload): void {
    const active = this.active;
    if (active?.block.id === pairingID) active.block.removeAttribute("id");
    // The patch replaced the block after all: there is nothing left to edit.
    if (active && !this.host.root.contains(active.block)) this.end();
    if (this.rendersOwnEdit) return;
    this.chain = { renderID: payload.renderID, version: payload.version, posted: 0 };
    this.shadow = payload.text;
    this.fileKind = payload.fileKind;
  }

  /** The render could not be shown, so the page shows another source than the document's. */
  renderFailed(): void {
    this.end();
    this.chain = undefined;
  }

  private isOwn(payload: RenderPayload): boolean {
    const chain = this.chain;
    if (!chain || payload.fileKind !== this.fileKind) return false;
    // The source the page believes in, and no other, is what its own render shows.
    if (payload.text !== this.shadow) return false;
    const name = payload.textEdit;
    // Unnamed: the same text again before any edit, a resend.
    return name ? name.renderID === chain.renderID && name.sequence === chain.posted : chain.posted === 0;
  }

  private pointerDown(event: MouseEvent): void {
    if (!this.enabled || event.button !== 0 || !(event.target instanceof Node)) return;
    const element = event.target instanceof Element ? event.target : event.target.parentElement;
    // A link opens and a checkbox toggles, as before.
    if (element?.closest("a[href], input, button, summary")) return;
    const block = editableBlockFor(this.host.root, event.target);
    if (block && block === this.active?.block) return;
    this.end();
    if (block instanceof HTMLElement) this.begin(block);
  }

  /** Makes `block` editable when its text maps to the source. The browser then places the
   * caret where the pointer went down. */
  private begin(block: HTMLElement): void {
    const key = blockKey(this.host.root, block);
    const text = ownText(block);
    if (!this.chain || !key || text === "") return;
    const region = this.host.region(this.shadow, key.line) ?? { source: this.shadow, offset: 0, line: 1 };
    const scope = scopeForBlock(this.fileKind, region, key);
    const model = scope && modelForBlock(scope, key, text);
    if (!model) return;
    block.setAttribute("contenteditable", "plaintext-only");
    textEditGuard.block = block;
    this.active = { block, model, pending: undefined, composingFrom: undefined };
  }

  /** Ends the session. The block shows its source again: pending whitespace goes. */
  end(): void {
    const active = this.active;
    if (!active) return;
    this.active = undefined;
    textEditGuard.block = undefined;
    if (active.pending) {
      active.pending = undefined;
      show(active.block, active.model.text, undefined);
    }
    active.block.removeAttribute("contenteditable");
    if (document.activeElement === active.block) active.block.blur();
  }

  private beforeInput(event: InputEvent): void {
    const active = this.active;
    if (!active || !active.block.contains(event.target as Node)) return;
    // A composition cannot be cancelled. WebKit applies it, and `compositionEnd` reads it.
    if (event.isComposing || compositionInput.test(event.inputType)) return;
    event.preventDefault();
    // Between the end of a composition and its reading, nothing else may change the block.
    if (active.composingFrom !== undefined) return;
    const change = this.changeFor(event, active);
    if (!change) return;
    const current = this.text(active);
    const target = current.slice(0, change.start) + change.text + current.slice(change.end);
    this.commit(active, target, change.start + change.text.length);
  }

  private changeFor(event: InputEvent, active: ActiveBlock): TextChange | undefined {
    const inserts = insertions.has(event.inputType);
    if (!inserts && !deletions.test(event.inputType)) return undefined;
    const range = event.getTargetRanges?.()[0] ?? selectionRange();
    if (!range) return undefined;
    const start = ownOffset(active.block, range.startContainer, range.startOffset);
    const end = ownOffset(active.block, range.endContainer, range.endOffset);
    if (start === undefined || end === undefined || end < start) return undefined;
    if (!inserts) return end > start ? { start, end, text: "" } : undefined;
    const data = event.data ?? event.dataTransfer?.getData("text/plain") ?? "";
    // A line ending or a tab would be structure. Pasted lines become one.
    const text = data.replace(/[\t\n\r]+/g, " ");
    return text === "" && end === start ? undefined : { start, end, text };
  }

  private compositionStart(): void {
    const active = this.active;
    if (active) active.composingFrom = this.text(active);
  }

  private compositionEnd(): void {
    // WebKit finishes the commit after this event.
    setTimeout(() => {
      const active = this.active;
      const before = active?.composingFrom;
      if (!active || before === undefined) return;
      active.composingFrom = undefined;
      const target = this.text(active);
      if (target === before) return;
      const caret = caretOffset(active.block) ?? target.length;
      if (!this.commit(active, target, caret)) {
        show(active.block, withPending(before, active.pending), Math.min(caret, before.length));
      }
    }, 0);
  }

  /** The block's text as the user sees it, with pending whitespace as ordinary spaces. */
  private text(active: ActiveBlock): string {
    const text = ownText(active.block);
    const pending = active.pending;
    if (!pending) return text;
    const end = pending.offset + pending.length;
    return text.slice(0, pending.offset) + text.slice(pending.offset, end).replaceAll(noBreakSpace, " ") + text.slice(end);
  }

  /** Plans the change of the block's text to `target`, sends its source edit, and shows
   * it. False when no source edit shows that text. */
  private commit(active: ActiveBlock, target: string, caret: number): boolean {
    const chain = this.chain;
    if (!chain) return false;
    const plan = planTextEdit(active.model, target, caret, preferredRun(active));
    if (plan.kind === "rejected") return false;
    if (plan.kind === "edit") {
      chain.posted += 1;
      this.host.post({
        renderID: chain.renderID,
        version: chain.version,
        sequence: chain.posted,
        offset: plan.offset,
        length: plan.length,
        replacement: plan.replacement,
        expected: this.shadow.slice(plan.offset, plan.offset + plan.length),
      });
      this.shadow = this.shadow.slice(0, plan.offset) + plan.replacement + this.shadow.slice(plan.offset + plan.length);
      active.model = plan.model;
    }
    active.pending = plan.pending > 0 ? { offset: caret - plan.pending, length: plan.pending } : undefined;
    show(active.block, withPending(target, active.pending), caret);
    return true;
  }
}

/** A trailing space collapses in HTML, so pending whitespace is shown as no-break spaces. */
function withPending(text: string, pending: ActiveBlock["pending"]): string {
  if (!pending) return text;
  const end = pending.offset + pending.length;
  return text.slice(0, pending.offset) + noBreakSpace.repeat(pending.length) + text.slice(end);
}

function ownText(block: Element): string {
  return domOwnTextPieces(block).map((piece) => piece.node.data.slice(piece.from, piece.to)).join("");
}

function selectionRange(): AbstractRange | undefined {
  const selection = document.getSelection();
  return selection && selection.rangeCount > 0 ? selection.getRangeAt(0) : undefined;
}

/** The place of a DOM position in the block's own text. A position outside the block's
 * text nodes counts the text before it. */
function ownOffset(block: Element, container: Node, offset: number): number | undefined {
  if (!block.contains(container)) return undefined;
  const pieces = domOwnTextPieces(block);
  const piece = pieces.find((candidate) => candidate.node === container);
  if (piece) return piece.textStart + Math.min(Math.max(offset, piece.from), piece.to) - piece.from;
  const before = document.createRange();
  before.selectNodeContents(block);
  before.setEnd(container, offset);
  let length = 0;
  for (const candidate of pieces) {
    if (before.comparePoint(candidate.node, candidate.to) > 0) break;
    length = candidate.textStart + candidate.to - candidate.from;
  }
  return length;
}

function caretOffset(block: Element): number | undefined {
  const selection = document.getSelection();
  return selection?.focusNode ? ownOffset(block, selection.focusNode, selection.focusOffset) : undefined;
}

/** The run of the text node the caret is in, which decides between the two sides of a
 * formatting boundary. A text node starts where its run does: typing and pending
 * whitespace are at the caret, after that start. */
function preferredRun(active: ActiveBlock): number | undefined {
  const focus = document.getSelection()?.focusNode;
  const piece = domOwnTextPieces(active.block).find((candidate) => candidate.node === focus);
  if (!piece) return undefined;
  const index = active.model.runs.findIndex((run) => run.textStart <= piece.textStart && piece.textStart < run.textEnd);
  return index < 0 ? undefined : index;
}

/**
 * Makes the block's own text `text` by changing the text nodes that differ, and puts the
 * caret at `caret`. An insertion at the border of two text nodes goes into the one the
 * caret is in.
 */
function show(block: Element, text: string, caret: number | undefined): void {
  const pieces = domOwnTextPieces(block);
  const current = pieces.map((piece) => piece.node.data.slice(piece.from, piece.to)).join("");
  if (current !== text) {
    let prefix = 0;
    while (prefix < current.length && prefix < text.length && current[prefix] === text[prefix]) prefix += 1;
    let suffix = 0;
    while (suffix < current.length - prefix && suffix < text.length - prefix
      && current[current.length - 1 - suffix] === text[text.length - 1 - suffix]) suffix += 1;
    const removedEnd = current.length - suffix;
    const inserted = text.slice(prefix, text.length - suffix);
    const focus = document.getSelection()?.focusNode;
    const touching = pieces.filter((piece) => piece.textStart <= prefix && prefix <= piece.textStart + piece.to - piece.from);
    const home = touching.find((piece) => piece.node === focus) ?? touching[0] ?? pieces[pieces.length - 1];
    // From the last piece back, so that offsets in earlier nodes stay valid.
    for (const piece of [...pieces].reverse()) {
      const pieceEnd = piece.textStart + piece.to - piece.from;
      const from = Math.max(prefix, piece.textStart);
      const to = Math.min(removedEnd, pieceEnd);
      const insertion = piece === home ? inserted : "";
      if (to <= from && insertion === "") continue;
      const at = piece.from + Math.max(from, prefix) - piece.textStart;
      piece.node.replaceData(Math.min(at, piece.node.data.length), Math.max(0, to - from), insertion);
    }
  }
  if (caret === undefined) return;
  const selection = document.getSelection();
  const placed = domOwnTextPieces(block);
  const focus = selection?.focusNode;
  const holding = placed.filter((piece) => piece.textStart <= caret && caret <= piece.textStart + piece.to - piece.from);
  const target = holding.find((piece) => piece.node === focus) ?? holding[0];
  if (selection && target) selection.collapse(target.node, target.from + caret - target.textStart);
}
