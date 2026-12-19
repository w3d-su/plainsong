// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

import { headingIDPrefix } from "./heading-anchors";
import type { ActiveBlock } from "./text-edit-active";

export const textEditGuard = {
  active: undefined as ActiveBlock | undefined,
  get block() { return this.active?.block; },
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

function syncDescendantLines(target: Element, next: NodeListOf<Element>): boolean {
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
