// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

import { headingIDPrefix } from "./heading-anchors";
import type { ActiveBlock } from "./text-edit-active";
import { domOwnTextPieces } from "./text-edit-dom";
import type { Pending } from "./text-edit-view";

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
  const active = textEditGuard.active;
  const composition = active?.composition;
  const snapshot = composition?.snapshot;
  const target = snapshot ?? block;
  if (!syncDescendantLines(target, next)) return true;
  syncLinkTargets(target, rendered, composition ? composition.pending : active?.kind === "text" ? active.pending : undefined);
  // A nested block can have been edited just before this one.
  target.querySelectorAll("[data-line]").forEach((nested, index) => syncLinkTargets(nested, next[index]));
  if (snapshot) {
    syncDescendantLines(block, next);
    // Marked text moves the links in the page, so they are matched to the snapshot's by order.
    const links = snapshot.querySelectorAll("a");
    const shown = block.querySelectorAll("a");
    if (shown.length === links.length) shown.forEach((link, index) => takeAttribute(link, links[index], "href"));
  }
  takeAttribute(block, rendered, "data-line");
  if (rendered.id) block.id = rendered.id;
  else block.removeAttribute("id");
  return false;
}

export function syncDescendantLines(target: Element, next: NodeListOf<Element>): boolean {
  const current = target.querySelectorAll("[data-line]");
  if (current.length !== next.length || Array.from(current).some((element, index) => element.tagName !== next[index].tagName)) {
    return false;
  }
  current.forEach((element, index) => takeAttribute(element, next[index], "data-line"));
  return true;
}

/** A bare URL or e-mail address is its own link target, so typing in one changes where its
 * link goes. Each link of the edited block takes the target of the render's link at the same
 * place in the text. Text that is no link in the render any more opens nothing. */
function syncLinkTargets(block: Element, rendered: Element, pending?: Pending): void {
  if (!block.querySelector("a")) return;
  const next = linksByPlace(rendered);
  for (const [place, link] of linksByPlace(block, pending)) takeAttribute(link, next.get(place), "href");
}

/** The links in a block's own text by the place their text starts at. `pending` whitespace
 * is in the page only, and does not count. */
function linksByPlace(block: Element, pending?: Pending): Map<number, Element> {
  const links = new Map<number, Element>();
  let last: Element | null = null;
  for (const { node, textStart } of domOwnTextPieces(block)) {
    const link = node.parentElement?.closest("a") ?? null;
    if (link && link !== last) links.set(pending && textStart > pending.offset ? textStart - pending.length : textStart, link);
    last = link;
  }
  return links;
}

function takeAttribute(element: Element, source: Element | undefined, name: string): void {
  const value = source?.getAttribute(name) ?? null;
  if (value === null) element.removeAttribute(name);
  else if (element.getAttribute(name) !== value) element.setAttribute(name, value);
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
