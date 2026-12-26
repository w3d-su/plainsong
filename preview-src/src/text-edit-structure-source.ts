import { type Unit, endOf, linePrefix, nextMarker, renumberedTail, startOf } from "./text-edit-blocks";
import type { BlockKey } from "./text-edit-dom";
import type { BlockTextModel } from "./text-edit-plan";
import { type EditScope, type SourceNode, collectRuns, parseScope } from "./text-edit-source";

/**
 * A block that is in the page without text. Markdown has no empty paragraph, so the block
 * Return starts, and the paragraph whose last character was deleted, are not in the
 * source: their first text writes them. A heading or a list item left without text keeps
 * its marker in the source, and its first text goes after the marker.
 */
export interface PendingBlock {
  scope: EditScope;
  /** Where the block's text goes: an offset in the scope's source. */
  at: number;
  /** What the source gets before the block's text and after it: line endings, the prefix
   * of the lines of what the block is in, a list marker. */
  lead: string;
  trail: string;
  kind: Unit["kind"];
  /** The key of the element a render has for it, when the source has its marker. */
  marker?: BlockKey;
  /** Whether the preview wraps the text of the item in a paragraph. */
  loose: boolean;
  /** The source after `at` that is written again with the block: the numbers of the items
   * after a new one, or a blank line that keeps the next line's text out of it. */
  tail?: { end: number; text: string };
  /** For an item at the end of its list: the paragraph after the list that Return in the
   * empty item makes of it. */
  leaving?: PendingBlock;
}

/** UTF-16 range of the document and its replacement. */
export interface SourceEdit {
  offset: number;
  length: number;
  replacement: string;
  /** For a block written before the source at `offset`: where in `replacement` that source
   * goes on (text-edit-structure.ts). */
  rest?: number;
}

export type StructurePlan =
  | (SourceEdit & {
      kind: "edit";
      /** The block the caret is in after the edit, and the caret's place in its text. */
      model: BlockTextModel;
      caret: number;
      preferredRun?: number;
      /** The text left in the block the caret was in, when the caret is in another now. */
      stays?: string;
    })
  /** Nothing is written yet: the page gets an empty block. After the block Return was in,
   * the caret goes into it; before it, the caret stays at the start of the block's text. */
  | { kind: "pending"; block: PendingBlock; side: "after" | "before" }
  /** The block's text is gone from the source, and the block stays in the page, empty. */
  | (SourceEdit & { kind: "removed"; block: PendingBlock })
  /** What was left of an empty block is gone from the source, and the block from the page. */
  | (SourceEdit & { kind: "dropped" })
  | { kind: "rejected"; reason: string };

export const rejected = (reason: string): StructurePlan => ({ kind: "rejected", reason });

export interface Parsed {
  scope: EditScope;
  tree: SourceNode;
}

export function parse(scope: EditScope, source = scope.source): Parsed | undefined {
  const next = source === scope.source ? scope : { ...scope, source };
  try {
    return { scope: next, tree: parseScope(next) };
  } catch {
    return undefined;
  }
}

export function replaced(source: string, from: number, to: number, replacement: string): string {
  return source.slice(0, from) + replacement + source.slice(to);
}

/** What `block` shows of its own text. As in `modelIn`, a soft line break's CR LF or CR
 * shows as LF, and with `preserve` as a `<br>`, outside the text. */
export function ownText(block: SourceNode, scope: EditScope): string {
  let text = "";
  collectRuns(block, (node) => {
    const value = (node.value ?? "").replace(/\r\n?/g, "\n");
    text += scope.lineBreaks === "preserve" ? value.replaceAll("\n", "") : value;
  });
  return text;
}

/** The line endings and line prefix that start a block after `unit`, among its siblings. */
export function leadAfter(unit: Unit, scope: EditScope): string {
  const source = scope.source;
  if (unit.kind !== "item") {
    const prefix = linePrefix(source, startOf(unit.content));
    return `${scope.eol}${prefix.trimEnd()}${scope.eol}${prefix}`;
  }
  const prefix = linePrefix(source, startOf(unit.node));
  const marker = nextMarker(source.slice(startOf(unit.node), startOf(unit.content)));
  return `${scope.eol}${unit.parent.spread === true ? `${prefix.trimEnd()}${scope.eol}` : ""}${prefix}${marker}`;
}

/**
 * The blank line a new paragraph after `node`, a heading or a list, needs when the next line
 * has text: that text ended the heading or list, and would go on with the paragraph.
 */
export function blankLineAfter(node: SourceNode, scope: EditScope): string {
  const next = /^[ \t]*(?:\r\n|\r|\n)([^\r\n]*)/.exec(scope.source.slice(endOf(node)));
  if (next ? !/[^ \t>]/.test(next[1]) : !scope.followed) return "";
  return `${scope.eol}${linePrefix(scope.source, startOf(node)).trimEnd()}`;
}

/** What is written again after the block a Return adds after `unit`: the numbers of the items
 * after it, counted on, or the rest of a heading from `from`, and the blank line it needs. */
export function tailAfter(unit: Unit, scope: EditScope, from: number): PendingBlock["tail"] {
  const source = scope.source;
  if (unit.kind === "heading") {
    const [end, blank] = [endOf(unit.node), blankLineAfter(unit.node, scope)];
    return blank === "" ? undefined : { end, text: source.slice(from, end) + blank };
  }
  if (unit.kind !== "item") return undefined;
  const number = /^\d{1,9}/.exec(source.slice(startOf(unit.node), startOf(unit.node) + 9));
  const index = (unit.parent.children ?? []).indexOf(unit.node);
  return number ? renumberedTail(source, unit.parent, index, Number(number[0]) + 2, from) : undefined;
}
