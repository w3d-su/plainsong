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

/** What one block is planned against: the lines of the top-level block it is in. */
export interface EditScope extends SourceRegion {
  fileKind: PreviewFileKind;
  /** A definition for each identifier the region defines outside `source`. Whether `[x]`
   * or `[^x]` in the scope is a reference depends on them, so every parse of the scope has
   * them after it. */
  definitions: string;
}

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

const parsers = {
  md: unified().use(remarkParse).use(remarkGfm).use(withoutTextTransforms).use(remarkClosedFrontmatter).use(remarkMath),
  mdx: unified().use(remarkParse).use(remarkMdx).use(remarkGfm).use(withoutTextTransforms).use(remarkClosedFrontmatter).use(remarkMath),
};

/** The mdast the preview pipeline parses, before any transform. Throws on an MDX error. */
export function parseSource(fileKind: PreviewFileKind, source: string): SourceNode {
  return parsers[fileKind].parse(source) as unknown as SourceNode;
}

/** The tree of a scope: its blocks, then its definitions. */
export function parseScope(scope: EditScope): SourceNode {
  return parseSource(scope.fileKind, scope.definitions ? `${scope.source}\n\n${scope.definitions}` : scope.source);
}

/** The whole document as one scope. Planning against it parses the document for every
 * candidate edit: it is the reference `scopeForBlock` is tested against. */
export function documentScope(fileKind: PreviewFileKind, document: string): EditScope {
  return { fileKind, source: document, offset: 0, line: 1, definitions: "" };
}

/**
 * The scope of the block `key` names: the lines of the top-level block around it in
 * `region`, and the region's other definitions. Undefined when the region does not parse
 * or has no such block. `parsed` is the region's tree, for a caller that already has it.
 */
export function scopeForBlock(
  fileKind: PreviewFileKind,
  region: SourceRegion,
  key: BlockKey,
  parsed?: SourceNode,
): EditScope | undefined {
  let tree: SourceNode;
  try {
    tree = parsed ?? parseSource(fileKind, region.source);
  } catch {
    return undefined;
  }
  const top = (tree.children ?? []).find((child) => findSourceBlock(child, key, region.line) !== undefined);
  const from = top?.position?.start.offset;
  const to = top?.position?.end.offset;
  if (!top?.position || from === undefined || to === undefined) return undefined;

  // Whole lines: a list keeps the indentation its first marker has in the document.
  const start = region.source.lastIndexOf("\n", from - 1) + 1;
  const lineEnd = region.source.indexOf("\n", to);
  const end = lineEnd < 0 ? region.source.length : lineEnd;
  // Only that an identifier is defined matters to the scope, not what it is defined as.
  // The identifier is the label as written, normalized, so it is a label again.
  const definitions: string[] = [];
  const visit = (node: SourceNode) => {
    if (node === top) return;
    if (node.type === "definition") definitions.push(`[${String(node.identifier)}]: x`);
    if (node.type === "footnoteDefinition") definitions.push(`[^${String(node.identifier)}]: x`);
    (node.children ?? []).forEach(visit);
  };
  visit(tree);
  return {
    fileKind,
    source: region.source.slice(start, end),
    offset: region.offset + start,
    line: region.line + top.position.start.line - 1,
    definitions: definitions.join("\n\n"),
  };
}

/** The node of the block `key` names under `node`, whose positions count lines from
 * `firstLine` of the document. */
export function findSourceBlock(node: SourceNode, key: BlockKey, firstLine: number): SourceNode | undefined {
  const type = sourceTypeForTag[key.tag];
  let remaining = key.ordinal;
  let found: SourceNode | undefined;
  const visit = (candidate: SourceNode): boolean => {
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

/** Calls `add` for each `text` node that carries the block's own text, in order. */
export function collectRuns(block: SourceNode, add: (node: SourceNode) => void): void {
  const visit = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (child.type === "text") add(child);
      else if (isTransparent(block, node, child)) visit(child);
    }
  };
  visit(block);
}

/** What a block shows besides its own text: inline code, math, images, references. */
export function islands(block: SourceNode): string {
  const found: string[] = [];
  const visit = (node: SourceNode) => {
    for (const child of node.children ?? []) {
      if (child.type === "text") continue;
      if (isTransparent(block, node, child)) visit(child);
      else found.push(signature(child));
    }
  };
  visit(block);
  return found.join(",");
}

function isTransparent(block: SourceNode, parent: SourceNode, child: SourceNode): boolean {
  // A tight list item shows its paragraphs' text as its own.
  return transparentSourceTypes.has(child.type) || (block.type === "listItem" && parent === block && child.type === "paragraph");
}

const withoutPositions = (key: string, value: unknown) => (key === "position" || key === "data" ? undefined : value);

/** The tree without positions, and without the content of `opaque`. */
export function signature(node: SourceNode, opaque?: SourceNode): string {
  if (node === opaque) return "{opaque}";
  const fields = Object.keys(node)
    .filter((key) => key !== "position" && key !== "children" && key !== "data")
    .sort()
    .map((key) => `${key}:${JSON.stringify(node[key], withoutPositions)}`);
  const children = (node.children ?? []).map((child) => signature(child, opaque));
  return `{${fields.join(",")}[${children.join(",")}]}`;
}
