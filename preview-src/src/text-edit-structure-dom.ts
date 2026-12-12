// Preview text editing (docs/preview-text-editing-design.md §2.10): what Return, Shift-Return
// and Backspace do to the page. The source edit is planned in text-edit-structure.ts; the
// page shows its result at once, in elements shaped as the render of it will be, so that
// the patch that follows finds them where it puts its own. A block that is in the page
// only is marked, and the patch leaves it where it is (text-edit-guard.ts).

import { candidateBlocks, domIslands } from "./text-edit-dom";
import { isPageOnly, markPageOnlyBlock, pageOnlyAttribute } from "./text-edit-guard";

const taskCheckbox = 'input[data-task-checkbox="true"]';
const transparentTags = new Set(["A", "DEL", "EM", "STRONG"]);

/** A line break no render has: `line` keeps an empty line one line high, `break` is a
 * Shift-Return that waits for the text typed after it. */
function pageOnlyBreak(role: "line" | "break"): HTMLBRElement {
  const element = document.createElement("br");
  element.setAttribute(pageOnlyAttribute, role);
  return element;
}

/** The element that is one block among its siblings: the block, or its item when the
 * block is the only paragraph of an item in a loose list. */
export function unitElement(block: HTMLElement): HTMLElement {
  const parent = block.parentElement;
  return block.tagName === "P" && parent?.tagName === "LI" && parent.children.length === 1 ? parent : block;
}

/** Whether the block holds only text, the task checkbox and what the session added: no
 * island that would stay when its text goes. */
export function holdsOnlyText(block: Element): boolean {
  return domIslands(block).every((island) => island.matches(taskCheckbox) || isPageOnly(island));
}

/** Whether a collapsed DOM position is where the block's text starts: nothing before it
 * but the task checkbox and the formatting it is in. */
export function isAtBlockStart(block: Element, node: Node, offset: number): boolean {
  const before = document.createRange();
  before.selectNodeContents(block);
  try {
    before.setEnd(node, offset);
  } catch {
    return false;
  }
  const contents = before.cloneContents();
  if ((contents.textContent ?? "").replace(/^[\n ]+/, "") !== "") return false;
  return Array.from(contents.querySelectorAll("*")).every((element) =>
    transparentTags.has(element.tagName) || element.matches(taskCheckbox));
}

/** The block before `block` among its siblings when it is a paragraph or a heading. */
export function previousSiblingBlock(block: HTMLElement): HTMLElement | undefined {
  const previous = unitElement(block).previousElementSibling;
  return previous instanceof HTMLElement && previous.matches("p, h1, h2, h3, h4, h5, h6") && !isPageOnly(previous)
    ? previous
    : undefined;
}

/** A copy of the element without what places it: its line, its anchor, and editing. */
function emptyCopy<T extends HTMLElement>(element: T): T {
  const copy = element.cloneNode(false) as T;
  for (const name of ["data-line", "id", "contenteditable", pageOnlyAttribute]) copy.removeAttribute(name);
  return copy;
}

/** An unchecked copy of the block's task checkbox. It is disabled until a render brings
 * the item's own: the element it is in has no line yet, and a toggle would name another. */
function uncheckedCheckbox(block: Element): HTMLInputElement | undefined {
  const checkbox = block.querySelector<HTMLInputElement>(`:scope > ${taskCheckbox}`);
  if (!checkbox) return undefined;
  const copy = checkbox.cloneNode(false) as HTMLInputElement;
  copy.removeAttribute("checked");
  copy.checked = false;
  copy.disabled = true;
  return copy;
}

export type BlockKind = "paragraph" | "heading" | "item";

/** What a block of `kind` made beside `block` is: a paragraph, or an item with the marker
 * of `block`'s item and an unchecked box. `shell` is the element among the siblings. */
function newBlock(block: HTMLElement, kind: BlockKind): { shell: HTMLElement; editable: HTMLElement } {
  if (kind !== "item") {
    const paragraph = block.tagName === "P" ? emptyCopy(block) : document.createElement("p");
    return { shell: paragraph, editable: paragraph };
  }
  const unit = unitElement(block);
  const item = emptyCopy(unit);
  const editable = unit === block ? item : emptyCopy(block);
  if (editable !== item) item.append("\n", editable, "\n");
  const checkbox = uncheckedCheckbox(block);
  if (checkbox) editable.append(checkbox, " ");
  return { shell: item, editable };
}

/** Removes formatting elements a split left without text. */
function dropEmptyFormatting(block: Element): void {
  for (const element of Array.from(block.querySelectorAll("a, del, em, strong")).reverse()) {
    if (element.textContent === "") element.remove();
  }
}

/**
 * Return in the middle of `block`, at the DOM position `node`/`offset`: what follows goes
 * into a block of `kind` after it, with the formatting it is in. Returns the new editable
 * element; the caller shows the text the plan gives each block.
 */
export function splitBlock(block: HTMLElement, node: Node, offset: number, kind: BlockKind): HTMLElement {
  const moved = document.createRange();
  moved.setStart(node, offset);
  moved.setEnd(block, block.childNodes.length);
  const contents = moved.extractContents();
  const { shell, editable } = newBlock(block, kind);
  editable.append(contents);
  dropEmptyFormatting(block);
  dropEmptyFormatting(editable);
  unitElement(block).after("\n", shell);
  return editable;
}

/** Backspace at the start of `block`: its text goes to the end of `previous`, and the
 * block leaves the page. */
export function joinBlocks(previous: HTMLElement, block: HTMLElement): void {
  previous.append(...Array.from(block.childNodes));
  removeElement(unitElement(block));
}

/** Removes an element and the line ending before it, or after it when it is the first. */
export function removeElement(element: Element): void {
  const space = [element.previousSibling, element.nextSibling].find((node) => node !== null);
  if (space?.nodeType === Node.TEXT_NODE && space.textContent?.trim() === "") space.remove();
  element.remove();
}

/** Shift-Return at the DOM position `node`/`offset`: a line break as the render shows
 * one, `<br>` and a line ending that is not text. Returns the text node after it. */
export function insertBreak(node: Node, offset: number): Text {
  const at = document.createRange();
  at.setStart(node, offset);
  const element = document.createElement("br");
  at.insertNode(element);
  const after = element.nextSibling;
  if (after instanceof Text) {
    after.insertData(0, "\n");
    return after;
  }
  const text = document.createTextNode("\n");
  element.after(text);
  return text;
}

/** Shift-Return at the end of a block, at the DOM position `node`/`offset`: a break that
 * waits for the text typed after it, and the line break that shows the line it starts.
 * The caret goes between them. */
export function showWaitingBreak(node: Node, offset: number): void {
  const at = document.createRange();
  at.setStart(node, offset);
  const line = pageOnlyBreak("line");
  at.insertNode(line);
  line.before(pageOnlyBreak("break"));
  const parent = line.parentNode!;
  document.getSelection()?.collapse(parent, Array.prototype.indexOf.call(parent.childNodes, line));
}

/** Whether a collapsed DOM position is just after the break that waits in `block`. */
export function isAfterWaitingBreak(block: Element, node: Node, offset: number): boolean {
  const waiting = block.querySelector(`br[${pageOnlyAttribute}="break"]`);
  const line = block.querySelector(`br[${pageOnlyAttribute}="line"]`);
  if (!waiting || !line) return false;
  const between = document.createRange();
  between.setStartAfter(waiting);
  between.setEndBefore(line);
  return between.isPointInRange(node, offset);
}

/** Removes the line breaks the session added to `block`, but `keep`. */
export function removePageOnlyBreaks(block: Element, keep?: Element): void {
  for (const element of Array.from(block.querySelectorAll(`br[${pageOnlyAttribute}]`))) {
    if (element !== keep) element.remove();
  }
}

/** An empty block of `kind` after or before `block`'s element, in the page only. */
export function emptyBlockBeside(
  block: HTMLElement, kind: BlockKind, side: "after" | "before",
): { shell: HTMLElement; editable: HTMLElement } {
  const made = newBlock(block, kind);
  made.editable.append(pageOnlyBreak("line"));
  markPageOnlyBlock(made.shell);
  const unit = unitElement(block);
  if (side === "after") unit.after("\n", made.shell);
  else unit.before(made.shell, "\n");
  return made;
}

/** Return in the empty item `editable` at the end of its list: an empty paragraph after
 * the list takes its place, in the page only. */
export function emptyParagraphAfterList(item: HTMLElement): { shell: HTMLElement; editable: HTMLElement } | undefined {
  const list = item.parentElement;
  if (item.tagName !== "LI" || !list) return undefined;
  removeElement(item);
  const paragraph = document.createElement("p");
  paragraph.append(pageOnlyBreak("line"));
  markPageOnlyBlock(paragraph);
  list.after("\n", paragraph);
  return { shell: paragraph, editable: paragraph };
}

/**
 * The block whose last character was deleted, left in the page without text; its task
 * checkbox stays. Where the source keeps its marker the render shows an empty element, and
 * an item in a loose list then has no paragraph: the item is the editable element. Where
 * the source has none of it, its element is in the page only. Returns the editable element
 * and that element.
 */
export function emptyInPlace(block: HTMLElement, sourceKeepsMarker: boolean): { editable: HTMLElement; shell?: HTMLElement } {
  const unit = unitElement(block);
  const checkbox = block.querySelector<HTMLInputElement>(`:scope > ${taskCheckbox}`);
  const editable = sourceKeepsMarker ? unit : block;
  editable.replaceChildren(...(checkbox ? [checkbox, " "] : []), pageOnlyBreak("line"));
  if (sourceKeepsMarker) return { editable };
  // Its element has no line now, and a toggle would name another.
  if (checkbox) checkbox.disabled = true;
  unit.removeAttribute("data-line");
  block.removeAttribute("data-line");
  markPageOnlyBlock(unit);
  return { editable, shell: unit };
}

/**
 * The first text of an empty block, which now is in the source. An item in a loose list
 * gets the paragraph the render puts its text in. Returns the editable element.
 */
export function fillEmptyBlock(editable: HTMLElement, text: string, loose: boolean): HTMLElement {
  const checkbox = editable.querySelector<HTMLInputElement>(taskCheckbox);
  let target = editable;
  if (loose && editable.tagName === "LI") {
    target = document.createElement("p");
    editable.replaceChildren("\n", target, "\n");
  }
  target.replaceChildren(...(checkbox ? [checkbox, " "] : []), text);
  for (const element of [editable, unitElement(target)]) element.removeAttribute(pageOnlyAttribute);
  return target;
}

/** Puts the caret in an empty block, before the line break that keeps it one line high. */
export function caretInEmptyBlock(editable: HTMLElement): void {
  const line = Array.from(editable.childNodes).findIndex(isPageOnly);
  document.getSelection()?.collapse(editable, line < 0 ? editable.childNodes.length : line);
}

/** The editable block before `element` in the page, which the caret goes to the end of
 * when Backspace removes an empty block. */
export function previousEditable(root: Element, element: Element): HTMLElement | undefined {
  let found: HTMLElement | undefined;
  for (const candidate of candidateBlocks(root)) {
    if (candidate.contains(element) || element.contains(candidate)) continue;
    if (!(candidate.compareDocumentPosition(element) & Node.DOCUMENT_POSITION_FOLLOWING)) break;
    if (candidate instanceof HTMLElement) found = candidate;
  }
  return found;
}
