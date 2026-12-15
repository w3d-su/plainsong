// Preview text editing (docs/preview-text-editing-design.md §2.2, §2.5, §2.6): the editing
// session. One block is editable at a time. A change is planned as a source edit
// (text-edit-plan.ts), sent to Swift as part of a chain, and shown at once; the render that
// follows leaves the block alone.

import type { PreviewFileKind, RenderPayload, TextEditedPayload } from "./bridge";
import { type PreviewLineBreaks, previewLineBreaks } from "./line-breaks";
import { type BlockKey, blockForKey, blockKey, domOwnTextPieces, editableBlockFor } from "./text-edit-dom";
import { linedElementsIn, takeLines, textEditGuard } from "./text-edit-guard";
import { type BlockTextModel, commonPrefix, commonSuffix, modelForBlock, planTextEdit } from "./text-edit-plan";
import { type SourceRegion, scopeForBlock } from "./text-edit-source";
import {
  type Pending,
  type Side,
  caretOffset,
  insertPending,
  islandsSignature,
  ownOffset,
  ownText,
  placeCaret,
  rangeHoldsIsland,
  selectionRange,
  show,
  spacedPending,
  withPending,
} from "./text-edit-view";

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

/** The block as a composition found it. */
interface Composition {
  /** The block's own text as shown, and its pending whitespace. */
  from: string;
  pending: Pending | undefined;
  /** Its islands and nested blocks, which a composition must leave alone. */
  islands: string;
  /** Its children, put back before the composition is read or when it cannot be kept. */
  children: Node[];
  /** The elements of its children with a source line, whose lines a render during the
   * composition moves: the children put back take them. */
  lined: Element[];
  caret: number | undefined;
  /** `compositionend` has come, and the composition is read before anything else. */
  ended: boolean;
}

interface ActiveBlock {
  block: HTMLElement;
  model: BlockTextModel;
  /** Whitespace that is in the DOM only (§2.4). */
  pending: Pending | undefined;
  composition: Composition | undefined;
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
// A composition's own input, which WebKit applies whatever the page does.
const compositionInputs = new Set(["insertCompositionText", "deleteCompositionText", "insertFromComposition", "deleteByComposition"]);
/** The `id` the edited block and its rendered element share during a patch. */
const pairingID = "plainsong-text-edit-block";

export class TextEditSession {
  private enabled = false;
  private chain: Chain | undefined;
  /** The document's source as the preview believes it is: the chain's render and edits. */
  private shadow = "";
  /** The source of the last render patched, whose lines the page's `data-line`s count, and
   * the chain's edits after it, which the page shows and its line numbers do not. */
  private rendered = "";
  private unrendered: Array<{ sequence: number; offset: number; length: number; replacement: string }> = [];
  private fileKind: PreviewFileKind = "md";
  /** How the patched page shows a soft line break, which decides the blocks' own text. */
  private lineBreaks: PreviewLineBreaks = "standard";
  private active: ActiveBlock | undefined;
  private rendersOwnEdit = false;
  private compositionTimer: ReturnType<typeof setTimeout> | undefined;

  constructor(private readonly host: TextEditHost) {
    const root = host.root;
    root.addEventListener("mousedown", (event) => this.pointerDown(event), true);
    root.addEventListener("beforeinput", (event) => this.beforeInput(event as InputEvent));
    root.addEventListener("compositionstart", () => this.compositionStart());
    root.addEventListener("compositionend", () => this.compositionEnd());
    root.addEventListener("keydown", (event) => {
      // Escape in a composition is the input method's.
      if (event.key === "Escape" && !event.isComposing && this.active) this.end();
    });
    root.addEventListener("focusout", (event) => {
      const active = this.active;
      // The focus may leave from a link or checkbox in the block.
      if (!active || !(event.target instanceof Node) || !active.block.contains(event.target)) return;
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
   * the patch skips its block. Any other render ends the session first, and so does one
   * that shows soft line breaks another way: the block would keep the old way, and its
   * nested blocks with it, while the rest of the page changes. */
  willRender(payload: RenderPayload): void {
    this.rendersOwnEdit = this.isOwn(payload);
    if (!this.rendersOwnEdit || previewLineBreaks(payload.lineBreaks) !== this.lineBreaks) this.end();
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
    this.rendered = payload.text;
    this.lineBreaks = previewLineBreaks(payload.lineBreaks);
    const sequence = this.rendersOwnEdit ? payload.textEdit?.sequence ?? 0 : Number.POSITIVE_INFINITY;
    this.unrendered = this.unrendered.filter((edit) => edit.sequence > sequence);
    const active = this.active;
    if (active?.block.id === pairingID) active.block.removeAttribute("id");
    if (active && (!this.host.root.contains(active.block) || !active.block.hasAttribute("contenteditable"))) {
      active.pending = undefined;
      active.composition = undefined;
      this.end();
    }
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

  /** Only a render Swift names after the chain shows its edits. The same text without a
   * name can be another document's, or the editor's change and its undo. */
  private isOwn(payload: RenderPayload): boolean {
    const chain = this.chain;
    const name = payload.textEdit;
    if (!chain || !name || payload.fileKind !== this.fileKind) return false;
    if (name.renderID !== chain.renderID || name.sequence > chain.posted) return false;
    return name.sequence < chain.posted || payload.text === this.shadow;
  }

  private pointerDown(event: MouseEvent): void {
    if (!this.enabled || event.button !== 0 || !(event.target instanceof Node)) return;
    const element = event.target instanceof Element ? event.target : event.target.parentElement;
    // A link opens and a checkbox toggles, as before.
    if (element?.closest("a[href], input, button, summary")) return;
    const block = editableBlockFor(this.host.root, event.target);
    if (block && block === this.active?.block) {
      // Before the press moves the caret.
      this.readComposition();
      return;
    }
    this.end();
    if (block instanceof HTMLElement) this.begin(block);
  }

  /** Makes `block` editable when its text maps to the source. The browser then places the
   * caret where the pointer went down. */
  private begin(block: HTMLElement): void {
    const shown = blockKey(this.host.root, block);
    const key = shown && this.sourceKey(shown);
    const text = ownText(block);
    if (!this.chain || !key || text === "") return;
    const region = this.host.region(this.shadow, key.line) ?? { source: this.shadow, offset: 0, line: 1 };
    const found = scopeForBlock(this.fileKind, region, key);
    const scope = found && { ...found, lineBreaks: this.lineBreaks };
    const model = scope && modelForBlock(scope, key, text);
    if (!model) return;
    block.setAttribute("contenteditable", "plaintext-only");
    textEditGuard.block = block;
    this.active = { block, model, pending: undefined, composition: undefined };
  }

  /**
   * `key` with its line in the shadow. The page's line numbers are the last render's, and an
   * edit since that added or removed a line ending moved the lines after it: the line `key`
   * names there can hold another block of the same text. Undefined when an edit since
   * covers the start of the block's line.
   */
  private sourceKey(key: BlockKey): BlockKey | undefined {
    if (this.unrendered.length === 0) return key;
    let offset = lineStart(this.rendered, key.line);
    if (offset === undefined) return undefined;
    for (const edit of this.unrendered) {
      if (edit.offset >= offset) continue;
      if (edit.offset + edit.length > offset) return undefined;
      offset += edit.replacement.length - edit.length;
    }
    return { ...key, line: lineOf(this.shadow, offset) };
  }

  /** Ends the session. The block shows its source again: pending whitespace goes, and so
   * does marked text the input method has not committed. */
  end(): void {
    const active = this.active;
    if (!active) return;
    this.readComposition();
    this.active = undefined;
    textEditGuard.block = undefined;
    active.block.removeAttribute("contenteditable");
    const composition = active.composition;
    if (composition) {
      takeLines(composition.children, composition.lined);
      active.block.replaceChildren(...composition.children);
      active.pending = composition.pending;
    }
    if (active.pending) show(active.block, active.model.text, active.pending.offset);
    if (document.activeElement === active.block) active.block.blur();
  }

  private beforeInput(event: InputEvent): void {
    const active = this.active;
    if (!active || !(event.target instanceof Node) || !active.block.contains(event.target)) return;
    // A composition cannot be cancelled. WebKit applies it, and `compositionEnd` reads it.
    if (event.isComposing || compositionInputs.has(event.inputType) || active.composition?.ended === false) return;
    event.preventDefault();
    // The input's range is in the page as it is, with an ended composition that has not
    // been read: read it, then find the change's place in what the page shows then.
    const shown = ownText(active.block);
    const change = this.changeFor(event, active);
    this.readComposition();
    const moved = change && movedChange(change, shown, ownText(active.block));
    if (moved) this.apply(active, moved);
  }

  private changeFor(event: InputEvent, active: ActiveBlock): TextChange | undefined {
    const inserts = insertions.has(event.inputType);
    if (!inserts && !deletions.test(event.inputType)) return undefined;
    const range = event.getTargetRanges?.()[0] ?? selectionRange();
    if (!range || rangeHoldsIsland(active.block, range)) return undefined;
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
    if (!active) return;
    this.readComposition();
    const block = active.block;
    const children = Array.from(block.childNodes);
    active.composition = {
      from: ownText(block),
      pending: active.pending,
      islands: islandsSignature(block),
      children: children.map((node) => node.cloneNode(true)),
      lined: linedElementsIn(children),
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
   * taken back and applied as typing would be, or refused. */
  private readComposition(): void {
    const active = this.active;
    const composition = active?.composition;
    if (!active || !composition?.ended) return;
    clearTimeout(this.compositionTimer);
    active.composition = undefined;
    const block = active.block;
    const from = composition.from;
    const after = ownText(block);
    const intact = islandsSignature(block) === composition.islands;
    if (intact && after === from) return;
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
      takeLines(composition.children, composition.lined);
      block.replaceChildren(...composition.children);
      active.pending = composition.pending;
      placeCaret(block, start);
      if (!intact) return;
    }
    this.apply(active, { start, end, text: after.slice(start, after.length - suffix) });
  }

  /** Applies a change of the text the block shows, pending whitespace as spaces. A refused
   * change leaves the page as it was. */
  private apply(active: ActiveBlock, change: TextChange): boolean {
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
  private settlePending(active: ActiveBlock, change: TextChange): TextChange {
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
  private text(active: ActiveBlock): string {
    return spacedPending(ownText(active.block), active.pending);
  }

  /** Plans the change of the block's text to `target`, sends its source edit, and shows
   * it. False when no source edit shows that text. */
  private commit(active: ActiveBlock, target: string, caret: number): boolean {
    const chain = this.chain;
    if (!chain) return false;
    if (target === active.model.text) {
      // Pending whitespace was deleted: the source shows the text already.
      if (!active.pending) return false;
      active.pending = undefined;
      show(active.block, target, caret);
      placeCaret(active.block, caret);
      return true;
    }
    const plan = planTextEdit(active.model, target, caret, preferredRun(active));
    if (plan.kind === "rejected") return false;
    let side: Side | undefined;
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
      this.unrendered.push({ sequence: chain.posted, offset: plan.offset, length: plan.length, replacement: plan.replacement });
      side = insertionSide(active.model.text, plan.model, caret - plan.pending);
      active.model = plan.model;
    }
    active.pending = plan.pending > 0 ? { offset: caret - plan.pending, length: plan.pending } : undefined;
    placeCaret(active.block, caret, show(active.block, withPending(target, active.pending), caret, side));
    return true;
  }
}

const lineEnding = /\r\n|\r|\n/g;

/** The offset at which 1-based `line` of `text` starts, its lines ended as the parser ends
 * them. Undefined past the last line. */
function lineStart(text: string, line: number): number | undefined {
  if (line === 1) return 0;
  let count = 1;
  for (const match of text.matchAll(lineEnding)) {
    count += 1;
    if (count === line) return match.index + match[0].length;
  }
  return undefined;
}

/** The 1-based line of `text` that `offset` is on. */
function lineOf(text: string, offset: number): number {
  return (text.slice(0, offset).match(lineEnding)?.length ?? 0) + 1;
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

/** The side of a formatting boundary the planned edit inserted its text on: the text node
 * before it when the run it went into starts before it. The page puts it there too. */
function insertionSide(before: string, model: BlockTextModel, caret: number): Side | undefined {
  const after = model.text;
  const suffix = Math.min(commonSuffix(before, after), Math.max(0, after.length - caret));
  const start = Math.min(commonPrefix(before, after), before.length - suffix, after.length - suffix);
  const end = after.length - suffix;
  if (end === start) return undefined;
  const run = model.runs.find((candidate) => candidate.textStart <= start && end <= candidate.textEnd);
  return run && (run.textStart < start ? "before" : "after");
}

/** The place of `change`, made in the block's text `before`, in its text `after`, or
 * undefined when the text it was in changed. */
function movedChange(change: TextChange, before: string, after: string): TextChange | undefined {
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
