// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

import { headingIDPrefix } from "./heading-anchors";

export const textEditGuard: { block: Element | undefined } = { block: undefined };

/** Marks what the editing session puts in the page that no render has (§2.10): an empty
 * block that Return started or whose text was deleted, and the line breaks that keep an
 * empty line one line high. Its value names the element. A patch leaves it where it is. */
export const pageOnlyAttribute = "data-text-edit-page-only";

const pageOnlyBlockPrefix = "block-";

export function isPageOnly(node: Node): boolean {
  return node instanceof Element && node.hasAttribute(pageOnlyAttribute);
}

/** morphdom's key for a node: its `id`, as morphdom's own. While a heading is edited,
 * headings are matched by their place instead: a heading's `id` follows its text, and
 * morphdom replaces an element whose key changed where it would otherwise skip it. A block
 * in the page only has a key no render has: morphdom then passes it by, and offers it for
 * removal, which `keepsPageOnlyNode` refuses. */
export function previewNodeKey(node: Node): string | undefined {
  if (!(node instanceof Element)) return undefined;
  const pageOnly = node.getAttribute(pageOnlyAttribute);
  if (pageOnly?.startsWith(pageOnlyBlockPrefix)) return `plainsong-text-edit-${pageOnly}`;
  const id = node.getAttribute("id") || undefined;
  return id?.startsWith(headingIDPrefix) && textEditGuard.block?.matches("h1, h2, h3, h4, h5, h6") ? undefined : id;
}

/** morphdom's `onBeforeNodeDiscarded`: what the session put in the page stays. */
export function keepsPageOnlyNode(node: Node): boolean {
  return !isPageOnly(node);
}

let pageOnlyBlocks = 0;

/** Marks `element` as a block in the page only, with a name of its own. */
export function markPageOnlyBlock(element: Element): void {
  pageOnlyBlocks += 1;
  element.setAttribute(pageOnlyAttribute, `${pageOnlyBlockPrefix}${pageOnlyBlocks}`);
}
