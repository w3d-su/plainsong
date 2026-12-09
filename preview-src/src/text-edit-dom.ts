// Preview text editing (docs/preview-text-editing-design.md §2.3): which preview elements
// hold editable text, and which of their text nodes carry it.

/** A preview block that can hold editable text: its tag, its `data-line`, and its index
 * among the elements with that tag group and line. */
export interface BlockKey {
  tag: string;
  line: number;
  ordinal: number;
}

/** The mdast node type each editable block element is made from. */
export const sourceTypeForTag: Record<string, string> = {
  p: "paragraph",
  h1: "heading",
  h2: "heading",
  h3: "heading",
  h4: "heading",
  h5: "heading",
  h6: "heading",
  li: "listItem",
  td: "tableCell",
  th: "tableCell",
};

/** Inline elements whose text is ordinary source text. Every other element is an island. */
const transparentTags = new Set(["a", "del", "em", "strong"]);

const blockSelector = Object.keys(sourceTypeForTag).map((tag) => `${tag}[data-line]`).join(",");

function sameTypeSelector(tag: string, line: number): string {
  return Object.keys(sourceTypeForTag)
    .filter((other) => sourceTypeForTag[other] === sourceTypeForTag[tag])
    .map((other) => `${other}[data-line="${line}"]`)
    .join(",");
}

/** The section remark-rehype puts footnote definitions in. They are read-only (§3). */
const footnotesSelector = "section[data-footnotes]";

/** Every element that can hold editable text. */
export function candidateBlocks(root: Element): Element[] {
  return Array.from(root.querySelectorAll(blockSelector)).filter((element) => !element.closest(footnotesSelector));
}

/** The innermost editable block around `node`, or undefined when it is in an island or in
 * a footnote definition. */
export function editableBlockFor(root: Element, node: Node): Element | undefined {
  let element = node instanceof Element ? node : node.parentElement;
  while (element && element !== root) {
    const tag = element.tagName.toLowerCase();
    if (element.matches(blockSelector)) return element.closest(footnotesSelector) ? undefined : element;
    if (!isTransparent(element, tag)) return undefined;
    element = element.parentElement;
  }
  return undefined;
}

export function blockKey(root: Element, block: Element): BlockKey | undefined {
  const tag = block.tagName.toLowerCase();
  const line = Number.parseInt(block.getAttribute("data-line") ?? "", 10);
  if (!(tag in sourceTypeForTag) || !Number.isFinite(line)) return undefined;
  const ordinal = Array.from(root.querySelectorAll(sameTypeSelector(tag, line))).indexOf(block);
  return ordinal < 0 ? undefined : { tag, line, ordinal };
}

export function blockForKey(root: Element, key: BlockKey): Element | undefined {
  return root.querySelectorAll(sameTypeSelector(key.tag, key.line))[key.ordinal];
}

/** A piece of a block's own text inside one DOM text node. */
export interface DomTextPiece {
  node: Text;
  /** Offsets inside `node`. */
  from: number;
  to: number;
  /** Offset of the piece in the block's own text. */
  textStart: number;
}

/**
 * The text nodes that carry a block's own text, in order. Text in islands (code, math,
 * footnote references, MDX placeholders) and in nested blocks is left out, as are the
 * newlines and the task-marker space the HTML conversion adds.
 */
export function domOwnTextPieces(block: Element): DomTextPiece[] {
  const pieces: DomTextPiece[] = [];
  let textStart = 0;
  const visit = (parent: Element) => {
    for (const child of Array.from(parent.childNodes)) {
      if (child.nodeType === 3) {
        const text = child as Text;
        let from = 0;
        let to = text.data.length;
        const previous = text.previousSibling;
        const next = text.nextSibling;
        if (previous instanceof Element) {
          if ((previous.tagName === "BR" || isNestedBlock(previous)) && text.data.startsWith("\n")) from = 1;
          else if (previous.matches('input[data-task-checkbox="true"]') && text.data.startsWith(" ")) from = 1;
        } else if (previous === null && parent === block && text.data.startsWith("\n") && next instanceof Element && isNestedBlock(next)) {
          from = 1;
        }
        if (next instanceof Element && isNestedBlock(next) && to > from && text.data.endsWith("\n")) to -= 1;
        if (to > from) {
          pieces.push({ node: text, from, to, textStart });
          textStart += to - from;
        }
      } else if (child instanceof Element && isTransparent(child, child.tagName.toLowerCase())) {
        visit(child);
      }
    }
  };
  visit(block);
  return pieces;
}

/** Whether a DOM position in `node` is in the block's own text: not in an island or a
 * nested block. */
export function isInOwnText(block: Element, node: Node): boolean {
  if (!block.contains(node)) return false;
  for (let element = node instanceof Element ? node : node.parentElement; element && element !== block; element = element.parentElement) {
    if (!isTransparent(element, element.tagName.toLowerCase())) return false;
  }
  return true;
}

/** The elements of a block that hold none of its own text, outermost first: islands,
 * nested blocks, line breaks and the task checkbox. */
export function domIslands(block: Element): Element[] {
  const islands: Element[] = [];
  const visit = (parent: Element) => {
    for (const child of Array.from(parent.children)) {
      if (isTransparent(child, child.tagName.toLowerCase())) visit(child);
      else islands.push(child);
    }
  };
  visit(block);
  return islands;
}

export function domOwnText(block: Element): string {
  return domOwnTextPieces(block).map((piece) => piece.node.data.slice(piece.from, piece.to)).join("");
}

function isTransparent(element: Element, tag: string): boolean {
  if (!transparentTags.has(tag)) return false;
  return !element.hasAttribute("data-footnote-ref") && !element.hasAttribute("data-footnote-backref");
}

const nestedBlockTags = new Set(["BLOCKQUOTE", "DIV", "OL", "P", "PRE", "TABLE", "UL"]);

function isNestedBlock(element: Element): boolean {
  return nestedBlockTags.has(element.tagName) || element.hasAttribute("data-line") && !transparentTags.has(element.tagName.toLowerCase()) && element.tagName !== "SPAN";
}
