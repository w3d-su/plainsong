import { defaultHandlers } from "remark-rehype";
import type { VFile } from "vfile";
import { holeMarker, WholeDocumentRequired } from "./math";
import type { TreeNode } from "./mdx";

// How a document with footnotes renders in segments: docs/decisions/2026-12-31-footnotes-in-segments.md.

/** A footnote definition's lines, from line `line` of its segment. */
export interface FootnoteSource {
  identifier: string;
  text: string;
  line: number;
  /** What follows it in its segment. An open fence in it keeps blank lines or not, depending on that. */
  next?: "container" | "leaf";
}

/** The source of each footnote definition in the segment `text`. One inside another block has no
 * lines of its own, so the document renders whole. */
export function footnoteSources(tree: TreeNode, text: string): FootnoteSource[] | undefined {
  const found: FootnoteSource[] = [],
    blocks = tree.children ?? [],
    lineStart = (offset: number) => text.lastIndexOf("\n", offset - 1) + 1;
  blocks.forEach((block, i) => {
    if ((block.children ?? []).some(hasFootnotes)) throw new WholeDocumentRequired("nested footnote");
    if (block.type !== "footnoteDefinition") return;
    const { offset, line } = block.position!.start!,
      from = lineStart(offset!),
      next = blocks[i + 1];
    if (text.slice(from, offset).trim()) throw new WholeDocumentRequired("footnote after a mark");
    // Right after a line of text, or after indented code, a list may be text. The section has neither.
    const previous = blocks[i - 1]?.type ?? "",
      lineBefore = text.slice(text.lastIndexOf("\n", from - 2) + 1, from);
    if (
      !containerTypes.has(previous) &&
      (previous === "code" || /[^ \t\r\n]/u.test(lineBefore)) &&
      marksInNote.test(text.slice(from))
    )
      throw new WholeDocumentRequired("footnote after a line of text");
    found.push({
      identifier: (block as { identifier?: string }).identifier!,
      text: text.slice(from, next && lineStart(next.position!.start!.offset!)),
      line: line!,
      next: next && (containerTypes.has(next.type) ? "container" : "leaf"),
    });
  });
  return found.length ? found : undefined;
}

/** A definition whose text starts with the mark of a list or a block quote. */
const marksInNote = /^[^\S\n]*\[\^(?:\\.|[^\]\\])+\]:[^\S\n]*(?:>|(?:[-+*]|\d{1,9}[.)])(?:\s|$))/u;
const containerTypes = new Set(["blockquote", "footnoteDefinition", "list"]);
const hasFootnotes = (n: TreeNode): boolean =>
  n.type === "footnoteDefinition" || (n.children ?? []).some(hasFootnotes);

/** A footnote call whose number and place among the calls of its label are holes. */
export const footnoteCallHoles: typeof defaultHandlers.footnoteReference = (state, node) => {
  const calls = ((state.options.file as VFile).data.footnoteRefs ??= []),
    index = calls.push(node.identifier) - 1,
    call = defaultHandlers.footnoteReference(state, node),
    link = call.children[0] as TreeNode;
  link.properties!.id += holeMarker("S", index);
  link.children = [{ type: "text", value: holeMarker("N", index) }];
  // Nothing is left to number, so the segment gets no footnote section.
  state.footnoteCounts.clear();
  state.footnoteOrder.length = 0;
  return call;
};

/** Numbers footnote calls in the order of the document: the number of its label, and which call
 * of that label it is. */
export class FootnoteNumbers {
  private readonly labels = new Map<string, { number: number; calls: number }>();
  next(identifier: string): [string, string] {
    let label = this.labels.get(identifier);
    if (!label) this.labels.set(identifier, (label = { number: this.labels.size + 1, calls: 0 }));
    label.calls += 1;
    return [String(label.number), label.calls > 1 ? `-${label.calls}` : ""];
  }
}
