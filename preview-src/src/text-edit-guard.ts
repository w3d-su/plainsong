// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

import { headingIDPrefix } from "./heading-anchors";
import type { ActiveBlock } from "./text-edit-active";

export const textEditGuard = {
  active: undefined as ActiveBlock | undefined,
  pair: undefined as Element | undefined,
  get block() { return this.active?.block; },

  /** Copy the attributes the skipped block would have received. Give an unkeyed
   * pair a shared morphdom key without putting a temporary ID on either node:
   * a segment patch may insert the rendered subtree directly into the page. */
  pairBlock(block: HTMLElement, rendered: Element): void {
    for (const name of block.getAttributeNames()) {
      if (name !== "contenteditable" && !rendered.hasAttribute(name)) block.removeAttribute(name);
    }
    for (const name of rendered.getAttributeNames()) block.setAttribute(name, rendered.getAttribute(name) ?? "");
    this.pair = rendered.id ? undefined : rendered;
    // The box of an item Return made can be toggled once a render gives the item its line.
    const taskCheckbox = ':scope > input[data-task-checkbox="true"]';
    const box = block.querySelector<HTMLInputElement>(taskCheckbox);
    if (box?.disabled && rendered.querySelector(taskCheckbox)) box.disabled = false;
  },
};

export function shouldUpdateEditedBlock(block: Element, rendered: Element): boolean {
  const next = rendered.querySelectorAll("[data-line]");
  const snapshot = textEditGuard.active?.composition?.snapshot;
  if (!syncDescendantLines(snapshot ?? block, next)) return true;
  if (snapshot) syncDescendantLines(block, next);
  takeLine(block, rendered);
  if (rendered.id) block.id = rendered.id;
  else block.removeAttribute("id");
  return false;
}

export function syncDescendantLines(target: Element, next: NodeListOf<Element>): boolean {
  const current = target.querySelectorAll("[data-line]");
  if (current.length !== next.length || Array.from(current).some((element, index) => element.tagName !== next[index].tagName)) {
    return false;
  }
  current.forEach((element, index) => takeLine(element, next[index]));
  return true;
}

function takeLine(element: Element, source: Element): void {
  const line = source.getAttribute("data-line");
  if (line === null) element.removeAttribute("data-line");
  else if (element.getAttribute("data-line") !== line) element.setAttribute("data-line", line);
}

/** Marks what the editing session puts in the page that no render has (§2.10): an empty
 * block that Return started or whose text was deleted, and the line breaks that keep an
 * empty line one line high. Its value names the element. A patch leaves it where it is. */
export const pageOnlyAttribute = "data-text-edit-page-only";

const pageOnlyBlockPrefix = "block-";

export function isPageOnly(node: Node): boolean {
  return node instanceof Element && node.hasAttribute(pageOnlyAttribute);
}

/** morphdom's key for a node: its `id`, as morphdom's own. While a block is edited,
 * headings are matched by their place instead: a heading's `id` follows its text, which
 * the edit or a split of the heading changed, and morphdom takes the elements after a
 * heading whose key changed out of their places, the edited block with them. A block in the
 * page only has a key no render has: morphdom then passes it by, and offers it for removal,
 * which `keepsPageOnlyNode` refuses. */
export function previewNodeKey(node: Node): string | undefined {
  if (!(node instanceof Element)) return undefined;
  const pageOnly = node.getAttribute(pageOnlyAttribute);
  if (pageOnly?.startsWith(pageOnlyBlockPrefix)) return `plainsong-text-edit-${pageOnly}`;
  const pair = textEditGuard.pair;
  if (pair && (node === pair || node === textEditGuard.block)) return "plainsong-text-edit-block";
  const id = node.getAttribute("id") || undefined;
  return id?.startsWith(headingIDPrefix) && textEditGuard.block ? undefined : id;
}

/** morphdom's `onBeforeNodeDiscarded`: what the session put in the page stays, and so does
 * the line ending after it, which the patch would otherwise take as the next element's
 * place. Without it, the page's elements and the next render's no longer pair by place once
 * the session takes the block away, and the patch replaces or moves the one being edited. */
export function keepsPageOnlyNode(node: Node): boolean {
  if (isPageOnly(node)) return false;
  const before = node.previousSibling;
  return !(node.nodeType === Node.TEXT_NODE && node.textContent?.trim() === "" && before && isPageOnly(before));
}

let pageOnlyBlocks = 0;

/** Marks `element` as a block in the page only, with a name of its own. */
export function markPageOnlyBlock(element: Element): void {
  pageOnlyBlocks += 1;
  element.setAttribute(pageOnlyAttribute, `${pageOnlyBlockPrefix}${pageOnlyBlocks}`);
}
