// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

import { headingIDPrefix } from "./heading-anchors";

export const textEditGuard: { block: Element | undefined } = { block: undefined };

/**
 * morphdom's `onBeforeElUpdated` for the block being edited: whether the patch updates it.
 * It does not, but the block takes what the render changed around its text: a heading's
 * `id`, which follows the text rendered, and the `data-line`s of the block and of the
 * elements nested in it. The session finds a block in the source by its line, which must
 * count lines in the render, as every other element's does. Lines that do not pair by
 * count and tag cannot be taken: the patch then updates the block, editing attribute and
 * all, and the session ends.
 */
export function shouldUpdateEditedBlock(block: Element, rendered: Element): boolean {
  const lined = linedElements(block);
  const renderedLined = linedElements(rendered);
  if (lined.length !== renderedLined.length || lined.some((element, index) => element.tagName !== renderedLined[index].tagName)) {
    return true;
  }
  if (block.id !== rendered.id) block.id = rendered.id;
  lined.forEach((element, index) => takeLine(element, renderedLined[index]));
  return false;
}

/** `element` and the elements in it with a source line, in document order. */
function linedElements(element: Element): Element[] {
  return [element, ...element.querySelectorAll("[data-line]")];
}

/** The elements of `nodes`, and in them, with a source line, in document order. */
export function linedElementsIn(nodes: readonly Node[]): Element[] {
  return nodes.flatMap((node) => (node instanceof Element ? linedElements(node).filter((element) => element.hasAttribute("data-line")) : []));
}

/** Gives the copies of nodes the lines `lined`, the elements of those nodes with a source
 * line, have now: a render since the copies were made moved them, as it moves the lines
 * of the block being edited. */
export function takeLines(copies: readonly Node[], lined: readonly Element[]): void {
  linedElementsIn(copies).forEach((copy, index) => takeLine(copy, lined[index]));
}

/** Gives `element` the line `source` has, or none. */
function takeLine(element: Element, source: Element | undefined): void {
  const line = source?.getAttribute("data-line") ?? null;
  if (line === null) element.removeAttribute("data-line");
  else if (element.getAttribute("data-line") !== line) element.setAttribute("data-line", line);
}

/** morphdom's key for a node: its `id`, as morphdom's own. While a heading is edited,
 * headings are matched by their place instead: a heading's `id` follows its text, and
 * morphdom replaces an element whose key changed where it would otherwise skip it. */
export function previewNodeKey(node: Node): string | undefined {
  const id = node instanceof Element ? node.getAttribute("id") || undefined : undefined;
  return id?.startsWith(headingIDPrefix) && textEditGuard.block?.matches("h1, h2, h3, h4, h5, h6") ? undefined : id;
}
