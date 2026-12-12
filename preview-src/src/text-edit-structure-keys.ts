// Preview text editing (docs/preview-text-editing-design.md §2.10): Return, Shift-Return and
// Backspace in the editing session. Each is planned in text-edit-structure.ts, sent as one
// source edit that is an undo step of its own, and shown at once with the DOM operations of
// text-edit-structure-dom.ts. A key the plan refuses changes nothing.

import type { TextEditUndoStep } from "./bridge";
import { type ActiveBlock, type ActiveEmpty, type ActiveText, type SourceEdit, type TextChange, textState } from "./text-edit-active";
import { type BlockKey, blockKey } from "./text-edit-dom";
import { pageOnlyAttribute } from "./text-edit-guard";
import type { EditScope } from "./text-edit-source";
import { planBreak, planDrop, planFill, planJoin, planRemove, planReturn } from "./text-edit-structure";
import {
  emptyBlockBeside,
  emptyInPlace,
  emptyParagraphAfterList,
  fillEmptyBlock,
  holdsOnlyText,
  insertBreak,
  isAfterWaitingBreak,
  isAtBlockStart,
  joinBlocks,
  previousEditable,
  previousSiblingBlock,
  removeElement,
  removePageOnlyBreaks,
  showWaitingBreak,
  splitBlock,
  unitElement,
} from "./text-edit-structure-dom";
import { caretOffset, nodeOfRun, ownText, placeCaret, pointAt, preferredRun, show } from "./text-edit-view";

/** What the structure keys need of the editing session. */
export interface StructureSession {
  readonly root: HTMLElement;
  current(): ActiveBlock | undefined;
  /** Reads a composition that has ended. True when there was one. */
  readComposition(): boolean;
  /** Sends a source edit as part of the chain, and keeps the shadow source in step. */
  send(edit: SourceEdit, undoStep: TextEditUndoStep): void;
  /** The scope of the block `key` names with the blocks beside it. */
  neighbourScope(key: BlockKey): EditScope | undefined;
  /** Leaves the active block as it is in the page, no longer editable. */
  leave(): void;
  /** Makes `next` the active block. With `caret` it gets the focus and the caret. */
  activate(next: ActiveBlock, caret?: number, prefer?: Text): void;
  /** Ends the session, and begins one in `block` with the caret at the end of its text. */
  continueAtEnd(block: HTMLElement | undefined): void;
}

/** An empty block in the page only, and its editable element. */
interface Shell {
  shell: HTMLElement;
  editable: HTMLElement;
}

export class StructureKeys {
  /** The empty block Return at the start of the active block shows before it. It is the
   * active block's while that is active, and gets the caret when it is clicked. */
  private ghost: Shell | undefined;

  constructor(private readonly session: StructureSession) {}

  /** A key the session has not handled. True when the key is the structure's. */
  keyDown(event: KeyboardEvent): boolean {
    if (event.metaKey || event.ctrlKey) return false;
    if (event.key === "Enter") {
      this.lineKey(event.shiftKey ? "break" : "return");
      return true;
    }
    return event.key === "Backspace" && this.backspace();
  }

  /** Return, or Shift-Return as `break`. Return that ends a composition is the input
   * method's: the composition is read, and nothing else happens. */
  lineKey(kind: "return" | "break"): void {
    if (this.session.readComposition()) return;
    const active = this.session.current();
    if (active?.kind === "empty") {
      if (kind === "return") this.leaveList(active);
      return;
    }
    const caret = active && this.settle(active);
    if (!active || caret === undefined) return;
    if (kind === "return") this.split(active, caret);
    else this.lineBreak(active, caret);
  }

  /** A press in the empty block before the active one: the caret goes there. */
  pointerDown(target: Node): boolean {
    const ghost = this.shownGhost();
    const active = this.session.current();
    if (!ghost?.shell.contains(target) || active?.kind !== "text") return false;
    this.session.readComposition();
    const plan = planReturn(active.model, 0);
    if (plan.kind !== "pending" || plan.side !== "before") return false;
    this.ghost = undefined;
    tidy(active);
    this.session.leave();
    this.session.activate({ kind: "empty", block: ghost.editable, plan: plan.block, shell: ghost.shell, key: undefined, composition: undefined }, 0);
    return true;
  }

  /** The first text of an empty block: the block is written with it. */
  fill(active: ActiveEmpty, text: string): void {
    const plan = planFill(active.plan, text);
    if (plan.kind !== "edit") return;
    this.session.send(plan, "first");
    this.session.leave();
    const editable = fillEmptyBlock(active.block, text, active.plan.loose);
    this.session.activate(textState(editable, plan.model), plan.caret);
  }

  /** A change of the active block's text where a Shift-Return waits. Text typed at the break
   * is written with it; any other change drops the break first. True when it was written. */
  typeAfterBreak(active: ActiveText, change: TextChange): boolean {
    const waiting = active.waitingBreak;
    if (!waiting) return false;
    active.waitingBreak = undefined;
    const block = active.block;
    const element = block.querySelector(`br[${pageOnlyAttribute}="break"]`);
    const typed = change.start === waiting.caret && change.end === waiting.caret ? change.text : "";
    const plan = element && typed !== "" ? planBreak(active.model, waiting.caret, waiting.run, typed) : undefined;
    if (!element || plan?.kind !== "edit") {
      removePageOnlyBreaks(block);
      return false;
    }
    this.session.send(plan, "first");
    removePageOnlyBreaks(block, element);
    element.removeAttribute(pageOnlyAttribute);
    element.after(`\n${typed}`);
    show(block, plan.model.text, plan.caret);
    active.model = plan.model;
    placeCaret(block, plan.caret, nodeOfRun(block, plan.model, plan.preferredRun, plan.caret));
    return true;
  }

  /** The block's last character was deleted: its text goes from the source, and the block
   * stays in the page without it. */
  removeText(active: ActiveText): boolean {
    const scope = holdsOnlyText(active.block) ? this.session.neighbourScope(active.model.key) : undefined;
    const plan = scope && planRemove(scope, active.model.key);
    if (plan?.kind !== "removed") return false;
    const unit = unitElement(active.block);
    const shown = plan.block.inside && unit !== active.block ? blockKey(this.session.root, unit) : undefined;
    const key = !plan.block.inside ? undefined
      : unit === active.block ? active.model.key
      : shown && { tag: "li", line: active.model.key.line, ordinal: shown.ordinal };
    this.clear();
    this.session.send(plan, "own");
    this.session.leave();
    const { editable, shell } = emptyInPlace(active.block, plan.block.inside);
    this.session.activate({ kind: "empty", block: editable, plan: plan.block, shell, key, composition: undefined }, 0);
    return true;
  }

  /** Backspace in an empty block: it goes, and the caret goes to the end of the block
   * before it. */
  dropEmpty(active: ActiveEmpty): void {
    if (active.plan.inside) {
      const plan = planDrop(active.plan);
      if (plan.kind !== "dropped") return;
      this.session.send(plan, "own");
    }
    const element = active.shell ?? unitElement(active.block);
    const previous = previousEditable(this.session.root, element);
    this.session.leave();
    removeElement(element);
    this.session.continueAtEnd(previous);
  }

  /** Removes the empty block before the active one. */
  clear(): void {
    const ghost = this.ghost;
    this.ghost = undefined;
    if (ghost) removeElement(ghost.shell);
  }

  /** Before the patch of a render the session keeps. The empty block before the active one
   * leaves the page: no render has it, and the patch would move the active block to where
   * the render has that, which takes the caret and the focus out of it. */
  willPatch(): void {
    if (this.ghost) removeElement(this.ghost.shell);
  }

  /** The empty block before the active one, when the page has it. A patch that failed
   * between `willPatch` and `didRender` left it out. */
  private shownGhost(): Shell | undefined {
    if (this.ghost && !this.ghost.shell.isConnected) this.ghost = undefined;
    return this.ghost;
  }

  /** After the patch: the empty block goes back before the active one. */
  didRender(): void {
    const ghost = this.ghost;
    const active = this.session.current();
    if (!ghost) return;
    if (active?.kind === "text" && active.block.isConnected) unitElement(active.block).before(ghost.shell, "\n");
    else this.ghost = undefined;
  }

  private backspace(): boolean {
    this.session.readComposition();
    const active = this.session.current();
    if (!active) return false;
    if (active.kind === "empty") {
      this.dropEmpty(active);
      return true;
    }
    const selection = document.getSelection();
    const node = selection?.focusNode;
    if (!selection?.isCollapsed || !node) return false;
    const waiting = active.waitingBreak;
    if (waiting && isAfterWaitingBreak(active.block, node, selection.focusOffset)) {
      active.waitingBreak = undefined;
      removePageOnlyBreaks(active.block);
      placeCaret(active.block, waiting.caret);
      return true;
    }
    if (!isAtBlockStart(active.block, node, selection.focusOffset)) return false;
    this.join(active);
    return true;
  }

  /** The caret's place in the block's text once its pending whitespace and a waiting break
   * are gone: the break's when the caret is still after it. Undefined when the selection is
   * not a caret in the block's text. */
  private settle(active: ActiveText): number | undefined {
    const selection = document.getSelection();
    const node = selection?.focusNode;
    if (!selection?.isCollapsed || !node) return undefined;
    const waiting = active.waitingBreak;
    const caret = waiting && isAfterWaitingBreak(active.block, node, selection.focusOffset) ? waiting.caret : caretOffset(active.block);
    if (caret === undefined) return undefined;
    const pending = active.pending;
    const settled = !pending || caret <= pending.offset ? caret : caret - Math.min(caret - pending.offset, pending.length);
    tidy(active);
    placeCaret(active.block, settled);
    return settled;
  }

  /** Return in the text: the block is split, or an empty block starts after or before it. */
  private split(active: ActiveText, caret: number): void {
    const block = active.block;
    const plan = planReturn(active.model, caret, preferredRun(block, active.model));
    if (plan.kind === "pending") {
      if (plan.side === "before") {
        this.ghost = this.shownGhost() ?? emptyBlockBeside(block, plan.block.kind, "before");
        return;
      }
      this.clear();
      this.session.leave();
      const made = emptyBlockBeside(block, plan.block.kind, "after");
      this.session.activate({ kind: "empty", block: made.editable, plan: plan.block, shell: made.shell, key: undefined, composition: undefined }, 0);
      return;
    }
    const point = pointAt(block, caret);
    if (plan.kind !== "edit" || plan.stays === undefined || !point) return;
    this.clear();
    this.session.send(plan, "own");
    this.session.leave();
    const editable = splitBlock(block, point.node, point.offset, unitElement(block).tagName === "LI" ? "item" : "paragraph");
    show(block, plan.stays, plan.stays.length);
    show(editable, plan.model.text, 0);
    // The source has the edit: a page that cannot show it is shown by the render.
    if (ownText(block) !== plan.stays || ownText(editable) !== plan.model.text) return;
    this.session.activate(textState(editable, plan.model), plan.caret);
  }

  /** Shift-Return in the text: a hard line break. At the end of the text it waits for the
   * text typed after it, as a break needs text after it. */
  private lineBreak(active: ActiveText, caret: number): void {
    const block = active.block;
    const run = preferredRun(block, active.model);
    const point = pointAt(block, caret);
    if (!point) return;
    const plan = planBreak(active.model, caret, run);
    if (plan.kind === "edit") {
      this.session.send(plan, "own");
      insertBreak(point.node, point.offset);
      show(block, plan.model.text, plan.caret);
      active.model = plan.model;
      placeCaret(block, plan.caret, nodeOfRun(block, plan.model, plan.preferredRun, plan.caret));
      return;
    }
    if (planBreak(active.model, caret, run, "x").kind !== "edit") return;
    showWaitingBreak(point.node, point.offset);
    active.waitingBreak = { caret, run };
  }

  /** Backspace at the start of the text: the block joins the one before it. */
  private join(active: ActiveText): void {
    const ghost = this.shownGhost();
    if (ghost && unitElement(active.block).previousElementSibling === ghost.shell) {
      this.clear();
      return;
    }
    const previous = previousSiblingBlock(active.block);
    const scope = previous && this.session.neighbourScope(active.model.key);
    const plan = scope && planJoin(scope, active.model.key);
    if (!previous || plan?.kind !== "edit") return;
    // The page shows the block before as the plan found it, or the join is not shown.
    if (ownText(previous) !== plan.model.text.slice(0, plan.caret) || plan.model.key.tag !== previous.tagName.toLowerCase()) return;
    tidy(active);
    this.session.send(plan, "own");
    this.session.leave();
    joinBlocks(previous, active.block);
    show(previous, plan.model.text, plan.caret);
    this.session.activate(textState(previous, plan.model), plan.caret, nodeOfRun(previous, plan.model, plan.preferredRun, plan.caret));
  }

  /** Return in an empty item at the end of its list: an empty paragraph after the list
   * takes its place. */
  private leaveList(active: ActiveEmpty): void {
    const leaving = active.plan.leaving;
    const item = active.shell;
    if (!leaving || !item) return;
    this.session.leave();
    const made = emptyParagraphAfterList(item);
    if (!made) return;
    this.session.activate({ kind: "empty", block: made.editable, plan: leaving, shell: made.shell, key: undefined, composition: undefined }, 0);
  }
}

/** Drops the active block's pending whitespace and a waiting break from the page. */
function tidy(active: ActiveText): void {
  if (active.pending) show(active.block, active.model.text, active.pending.offset);
  active.pending = undefined;
  active.waitingBreak = undefined;
  removePageOnlyBreaks(active.block);
}
