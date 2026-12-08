// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

import { headingIDPrefix } from "./heading-anchors";

export const textEditGuard: { block: Element | undefined } = { block: undefined };

/** morphdom's key for a node: its `id`, as morphdom's own. While a heading is edited,
 * headings are matched by their place instead: a heading's `id` follows its text, and
 * morphdom replaces an element whose key changed where it would otherwise skip it. */
export function previewNodeKey(node: Node): string | undefined {
  const id = node instanceof Element ? node.getAttribute("id") || undefined : undefined;
  return id?.startsWith(headingIDPrefix) && textEditGuard.block?.matches("h1, h2, h3, h4, h5, h6") ? undefined : id;
}
