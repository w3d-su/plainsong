// Preview text editing (docs/preview-text-editing-design.md §2.3, §2.4): the Markdown side
// of the mapping. A block is planned against its scope, the top-level block it is in, so
// that planning a keystroke parses that block and not the document.

import remarkGfm from "remark-gfm";
import remarkMath from "remark-math";
import remarkMdx from "remark-mdx";
import remarkParse from "remark-parse";
import { type Processor, unified } from "unified";
import type { PreviewFileKind } from "./bridge";
import { remarkClosedFrontmatter } from "./frontmatter";
import type { PreviewLineBreaks } from "./line-breaks";
import { type BlockKey, sourceTypeForTag } from "./text-edit-dom";

export interface SourceNode {
  type: string;
  value?: string;
  children?: SourceNode[];
  position?: {
    start: { line: number; offset?: number };
    end: { line: number; offset?: number };
  };
  [key: string]: unknown;
}

/** A part of the document made of whole top-level blocks: the document itself, or a
 * segment of it that parses on its own to what it is in the document. */
export interface SourceRegion {
  source: string;
  /** UTF-16 offset of `source` in the document, and the 1-based line it starts on. */
  offset: number;
  line: number;
}

/** What one block is planned against: the top-level block it is in, with the top-level
 * blocks before it back to a blank line (`scopeForBlock`). */
export interface EditScope extends SourceRegion {
  fileKind: PreviewFileKind;
  /** A definition for each identifier the region defines outside `source`. Whether `[x]`
   * or `[^x]` in the scope is a reference depends on them, so `parseScope` puts them after
   * any source that could hold a reference. */
  definitions: string;
  /** The line ending the document uses here. An edit that adds a line adds this one. */
  eol: string;
  /** Whether the line after `source` has text. The scope does not have that text, which
   * could go on with a paragraph written at its end. */
  followed?: boolean;
  /** How the page shows a soft line break (`project-reference.md` §7.2). With `preserve`
   * it is a `<br>`, which holds no text, so the block's own text leaves it out (§2.3).
   * Missing is `standard`. */
  lineBreaks?: PreviewLineBreaks;
}

const lineEnding = /\r\n|\r|\n/;

/**
 * Drops the tree transforms of the Markdown extensions registered so far. remark-gfm has
 * one: it links `www.x` and `a@b.c` left in text nodes, and the text nodes it makes have no
 * positions. Without it those links are missing from the tree, and their text keeps its
 * source range. The preview shows the same text either way.
 */
function withoutTextTransforms(this: Processor) {
  const data = this.data() as { fromMarkdownExtensions?: unknown[] };
  const strip = (extension: unknown): unknown =>
    Array.isArray(extension) ? extension.map(strip) : { ...(extension as object), transforms: undefined };
  data.fromMarkdownExtensions = (data.fromMarkdownExtensions ?? []).map(strip);
}

function makeParser(fileKind: PreviewFileKind) {
  const parser = unified().use(remarkParse);
  if (fileKind === "mdx") parser.use(remarkMdx);
  return parser.use(remarkGfm).use(withoutTextTransforms).use(remarkClosedFrontmatter).use(remarkMath);
}

const parsers: Partial<Record<PreviewFileKind, ReturnType<typeof makeParser>>> = {};

/** The mdast the preview pipeline parses, before any transform, with its offsets counted in
 * `source`. Throws on an MDX error. */
export function parseSource(fileKind: PreviewFileKind, source: string): SourceNode {
  const parser = parsers[fileKind] ??= makeParser(fileKind);
  const tree = parser.parse(source) as unknown as SourceNode;
  const start = sourceStart(source);
  if (start > 0) shiftOffsets(tree, start);
  return tree;
}

/** Where the text of `source` starts: after a U+FEFF that starts it, which micromark drops
 * and does not count. */
export function sourceStart(source: string): number {
  return source.charCodeAt(0) === 0xfeff ? 1 : 0;
}

function shiftOffsets(node: SourceNode, by: number): void {
  const shifted = <Point extends { offset?: number }>(point: Point): Point =>
    (point.offset === undefined ? point : { ...point, offset: point.offset + by });
  if (node.position) node.position = { start: shifted(node.position.start), end: shifted(node.position.end) };
  for (const child of node.children ?? []) shiftOffsets(child, by);
}

/** The tree of a scope: its blocks, then its definitions when the scope has a `[` before a
 * `]`, which every reference needs. `ownTree` leaves the definitions out again. */
export function parseScope(scope: EditScope): SourceNode {
  const open = scope.source.indexOf("[");
  const mayReference = open >= 0 && scope.source.indexOf("]", open) >= 0;
  return parseSource(scope.fileKind, scope.definitions && mayReference ? `${scope.source}\n\n${scope.definitions}` : scope.source);
}

/** The part of a scope's tree that is the scope's source, without the definitions
 * `parseScope` may add after it. */
export function ownTree(tree: SourceNode, scope: EditScope): SourceNode {
  return { ...tree, children: (tree.children ?? []).filter((child) => (child.position?.start.offset ?? 0) < scope.source.length) };
}

/** The whole document as one scope. Planning against it parses the document for every
 * candidate edit: it is the reference `scopeForBlock` is tested against. */
export function documentScope(fileKind: PreviewFileKind, document: string): EditScope {
  return { fileKind, source: document, offset: 0, line: 1, definitions: "", eol: lineEnding.exec(document)?.[0] ?? "\n" };
}

/**
 * The scope of the block `key` names: the top-level block around it in `region` with the
 * blocks before it back to a blank line, and the region's other definitions. Undefined when
 * the region does not parse or has no such block. `parsed` is the region's tree, for a
 * caller that already has it. `neighbours` adds that many top-level blocks on each side,
 * before the blocks back to a blank line: an edit that joins or removes a block is checked
 * against what is next to it.
 */
export function scopeForBlock(
  fileKind: PreviewFileKind,
  region: SourceRegion,
  key: BlockKey,
  parsed?: SourceNode,
  neighbours = 0,
): EditScope | undefined {
  let tree: SourceNode;
  try {
    tree = parsed ?? parseSource(fileKind, region.source);
  } catch {
    return undefined;
  }
  const children = tree.children ?? [];
  const block = findSourceBlock(tree, key, region.line);
  const index = block ? children.findIndex((child) => contains(child, block)) : -1;
  if (index < 0) return undefined;
  const top = children[Math.min(children.length - 1, index + neighbours)];
  // A block's first line can change the block just above it when no blank line is between
  // them (`x|-` under a link definition makes the definition a table header), so the scope
  // starts with the blocks back to a blank line, where a segment can start too.
  let firstIndex = Math.max(0, index - neighbours);
  while (firstIndex > 0 && follows(children[firstIndex - 1], children[firstIndex])) firstIndex -= 1;
  const first = children[firstIndex];

  const source = region.source;
  let start = first.position!.start.offset!;
  let end = top.position!.end.offset!;
  let line = region.line + first.position!.start.line - 1;
  // From the indentation of the first line, which a list's markers are measured from, to
  // the spaces after the last. Not the rest of the last line: in MDX another block can
  // share it (`</A><B>`).
  while (start > 0 && (source[start - 1] === " " || source[start - 1] === "\t")) start -= 1;
  while (end < source.length && (source[end] === " " || source[end] === "\t")) end += 1;
  // Then the line ending before the first line, so that nothing at the scope's start is
  // read as the start of a document: a parser drops U+FEFF there, and an edit can bring
  // one there. At the start of the region the scope keeps the region's own U+FEFF.
  if (start > 0) {
    if (source[start - 1] === "\n" || source[start - 1] === "\r") {
      start -= 1;
      line -= 1;
    } else if (start === sourceStart(source)) {
      start = 0;
    } else {
      return undefined;
    }
  }

  // Only that an identifier is defined matters to the scope, not what it is defined as.
  const definitions = new Set<string>();
  const visit = (node: SourceNode) => {
    const from = node.position?.start.offset;
    const to = node.position?.end.offset;
    if (from !== undefined && to !== undefined && from >= start && to <= end) return;
    if (node.type === "definition") definitions.add(`[${definitionLabel(String(node.identifier))}]: x`);
    if (node.type === "footnoteDefinition") definitions.add(`[^${String(node.identifier)}]: x`);
    (node.children ?? []).forEach(visit);
  };
  visit(tree);
  return {
    fileKind,
    source: source.slice(start, end),
    offset: region.offset + start,
    line,
    definitions: Array.from(definitions).join("\n\n"),
    // The ending of the scope's last line, or the first there is when it is the last line.
    eol: (lineEnding.exec(source.slice(end)) ?? lineEnding.exec(source))?.[0] ?? "\n",
    followed: /^(?:\r\n|\r|\n)[ \t]*[^ \t\r\n]/.test(source.slice(end)),
  };
}

/**
 * Whether the tree has `neighbours` top-level blocks before and after the one that holds the
 * block `key` names, as a scope with them needs. A region's tree that has not is a segment
 * whose neighbour is in the next segment or the one before. Undefined when the block is not
 * in the tree.
 */
export function neighboursIn(
  tree: SourceNode, key: BlockKey, firstLine: number, neighbours: number,
): { before: boolean; after: boolean } | undefined {
  const children = tree.children ?? [];
  const block = findSourceBlock(tree, key, firstLine);
  const index = block ? children.findIndex((child) => contains(child, block)) : -1;
  return index < 0 ? undefined : { before: index >= neighbours, after: index + neighbours < children.length };
}

/** Whether `next` starts on the line `previous` ends on or on the line after it. */
function follows(previous: SourceNode, next: SourceNode): boolean {
  const end = previous.position?.end.line;
  const start = next.position?.start.line;
  return end !== undefined && start !== undefined && end >= start - 1;
}

function contains(outer: SourceNode, inner: SourceNode): boolean {
  const from = outer.position?.start.offset;
  const to = outer.position?.end.offset;
  const innerFrom = inner.position?.start.offset;
  const innerTo = inner.position?.end.offset;
  return from !== undefined && to !== undefined && innerFrom !== undefined && innerTo !== undefined && from <= innerFrom && innerTo <= to;
}

/**
 * A link definition's identifier as a label that defines it again. The identifier is the
 * label as written, normalized, so it is a label already, except where normalizing trimmed
 * whitespace: before a `^`, which would start a footnote label, and after a backslash, which
 * would escape the closing bracket. A space goes back there.
 */
function definitionLabel(identifier: string): string {
  const label = identifier.startsWith("^") ? ` ${identifier}` : identifier;
  return /(?:^|[^\\])(?:\\\\)*\\$/.test(label) ? `${label} ` : label;
}

/** The node of the block `key` names under `node`, whose positions count lines from
 * `firstLine` of the document. Blocks in footnote definitions are read-only (§3) and are
 * never found. */
export function findSourceBlock(node: SourceNode, key: BlockKey, firstLine: number): SourceNode | undefined {
  const type = sourceTypeForTag[key.tag];
  let remaining = key.ordinal;
  let found: SourceNode | undefined;
  const visit = (candidate: SourceNode): boolean => {
    if (candidate.type === "footnoteDefinition") return false;
    if (candidate.type === type && candidate.position && candidate.position.start.line + firstLine - 1 === key.line) {
      if (remaining === 0) {
        found = candidate;
        return true;
      }
      remaining -= 1;
    }
    return (candidate.children ?? []).some(visit);
  };
  visit(node);
  return found;
}

const transparentSourceTypes = new Set(["delete", "emphasis", "link", "strong"]);

/** Calls `add` for each `text` node that carries the block's own text, in order, with the
 * transparent nodes between the block and that node, outermost first. */
export function collectRuns(block: SourceNode, add: (node: SourceNode, ancestors: SourceNode[]) => void): void {
  const ancestors: SourceNode[] = [];
  const visit = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (child.type === "text") {
        add(child, ancestors.slice());
      } else if (isTransparent(block, node, child)) {
        ancestors.push(child);
        visit(child);
        ancestors.pop();
      }
    }
  };
  visit(block);
}

/**
 * The formatting a text node's `ancestors` from `collectRuns` give it, as a key that two
 * characters share only when the same elements format them: each emphasis, strong, delete
 * and link, numbered in the order the block's text reaches it (`numbers` carries the count
 * from one text node to the next). A GFM literal autolink (`www.x`, `a@b.c`) is left out:
 * the text makes it wherever it is typed, and no escape prevents it. `source` is the scope's.
 */
export function formattingKey(ancestors: SourceNode[], source: string, numbers: Map<SourceNode, number>): string {
  const parts: string[] = [];
  for (const node of ancestors) {
    if (node.type === "link" && isLiteralAutolink(node, source)) continue;
    let number = numbers.get(node);
    if (number === undefined) {
      number = numbers.size;
      numbers.set(node, number);
    }
    parts.push(`${number}${signature({ ...node, children: [] })}`);
  }
  return parts.join("");
}

/** A link written with brackets (`[a](u)`) or angle brackets (`<u>`) starts with one; a
 * literal autolink starts with its text. */
function isLiteralAutolink(link: SourceNode, source: string): boolean {
  const offset = link.position?.start.offset;
  return offset !== undefined && source[offset] !== "[" && source[offset] !== "<";
}

/** What a block shows besides its own text: inline code, math, images, references. */
export function islands(block: SourceNode): string {
  return islandList(block).join(",");
}

export function islandList(block: SourceNode): string[] {
  const found: string[] = [];
  const visit = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (child.type === "text") continue;
      if (isTransparent(block, node, child)) visit(child);
      else found.push(signature(child));
    }
  };
  visit(block);
  return found;
}

export function isFormatting(node: SourceNode): boolean {
  return transparentSourceTypes.has(node.type);
}

function isTransparent(block: SourceNode, parent: SourceNode, child: SourceNode): boolean {
  // A tight list item shows its paragraphs' text as its own.
  return transparentSourceTypes.has(child.type) || (block.type === "listItem" && parent === block && child.type === "paragraph");
}

const withoutPositions = (key: string, value: unknown) => (key === "position" || key === "data" ? undefined : value);

/** A node's own fields: its type and what it says besides its children. */
export function nodeFields(node: SourceNode): string {
  return Object.keys(node)
    .filter((key) => key !== "position" && key !== "children" && key !== "data")
    .sort()
    .map((key) => `${key}:${JSON.stringify(node[key], withoutPositions)}`)
    .join(",");
}

/** The tree without positions, and without the content of `opaque`. */
export function signature(node: SourceNode, opaque?: SourceNode): string {
  if (node === opaque) return "{opaque}";
  const children = (node.children ?? []).map((child) => signature(child, opaque));
  return `{${nodeFields(node)}[${children.join(",")}]}`;
}

/**
 * The tree without positions, for an edit that changes which blocks there are. The nodes
 * in `opaque` are left out with their content, and neighbouring ones count as one: a block
 * and the two blocks it was split into leave the same outline. The nodes in `omitted` are
 * left out without a trace.
 */
export function outline(node: SourceNode, opaque: Set<SourceNode>, omitted?: Set<SourceNode>): string {
  const children: string[] = [];
  for (const child of node.children ?? []) {
    if (omitted?.has(child)) continue;
    if (!opaque.has(child)) children.push(outline(child, opaque, omitted));
    else if (children[children.length - 1] !== "{opaque}") children.push("{opaque}");
  }
  return `{${nodeFields(node)}[${children.join(",")}]}`;
}
