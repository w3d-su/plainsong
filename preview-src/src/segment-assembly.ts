import type { LinkDefinition } from "./document-labels";
import { type FootnoteSource, FootnoteNumbers } from "./footnotes";
import { HeadingSlugAllocator, headingIDPrefix, headingSlug } from "./headings";
import { expandMath, type PreviewMathSlots } from "./math";

/** One segment's HTML with assembly holes. */
export interface RenderedSegment {
  definitions?: LinkDefinition[];
  footnotes?: FootnoteSource[];
  /** The label of every footnote call, in order. Assembly numbers them. */
  footnoteRefs?: string[];
  isFootnoteSection?: boolean;
  pieces: string[];
  hasBlocks: boolean;
  rootNodeCount?: number;
  /** Base slugs. One with a footnote call is the heading's text with the holes of the numbers. */
  headingSlugs: string[];
  mathCount: number;
  mathHTML: string[];
  /** Code blocks that `prepareMermaidBlocks` turns into diagrams. */
  mermaidCount: number;
  hasEsm: boolean;
  /** MDX: the segment's ESM imports a binding. */
  importsBindings: boolean;
}
export interface MarkdownDOMSegment {
  source: RenderedSegment;
  /** What assembly put into the segment: heading IDs, then footnote numbers (`appendSegmentHTML`). */
  ids: string[];
  startLine: number;
  firstNode: number;
  endNode: number;
  mathOffset: number;
  mermaidOffset: number;
}
export interface PreviewRender {
  html: string;
  segments?: MarkdownDOMSegment[];
  hasMermaid: boolean;
  hasMath: boolean;
}

/** `ids`: the heading IDs, then the number and the ID suffix of each footnote call. */
export function appendSegmentHTML(
  output: string[],
  seg: RenderedSegment,
  startLine: number,
  ids: string[],
  mathOffset: number,
  slots?: PreviewMathSlots,
): void {
  const { pieces, mathHTML } = seg,
    calls = seg.headingSlugs.length;
  output.push(expandMath(pieces[0]!, mathHTML, slots));
  for (let i = 1; i < pieces.length; i += 3) {
    const kind = pieces[i],
      v = Number(pieces[i + 1]);
    output.push(
      kind === "L"
        ? String(v + startLine - 1)
        : kind === "M"
          ? String(v + mathOffset)
          : (ids[kind === "H" ? v : calls + 2 * v + (kind === "S" ? 1 : 0)] ?? ""),
      expandMath(pieces[i + 2]!, mathHTML, slots),
    );
  }
}

export function assemble(
  segments: Array<{ segment: RenderedSegment; startLine: number }>,
  slots?: PreviewMathSlots,
): PreviewRender {
  const canPlace =
    segments.every(({ segment }) => segment.rootNodeCount !== undefined) &&
    !segments.some(({ segment }, idx) => idx > 0 && segment.hasBlocks && segment.rootNodeCount === 0);
  const placements: MarkdownDOMSegment[] | undefined = canPlace ? [] : undefined,
    output: string[] = [],
    slugs = new HeadingSlugAllocator(),
    numbers = new FootnoteNumbers();
  let mathOffset = 0,
    mermaidOffset = 0,
    firstNode = 0,
    joined = false,
    hasMermaid = false,
    hasMath = false;
  for (const { segment, startLine } of segments) {
    const calls = (segment.footnoteRefs ?? []).flatMap((identifier) => numbers.next(identifier));
    const slug = (text: string) =>
      headingSlug(text.replace(/\0N(\d+)\0/gu, (_, call: string) => calls[2 * Number(call)] ?? "")) || "section";
    const ids = segment.headingSlugs.map(
      (base) => headingIDPrefix + slugs.next(base.includes("\0") ? slug(base) : base),
    );
    ids.push(...calls);
    hasMermaid ||= segment.mermaidCount > 0;
    hasMath ||= segment.mathCount > 0;
    // The root's nodes are joined by newlines before the MDX pipeline drops any, so a segment
    // joins when it had nodes, even if none reached its HTML.
    if (segment.hasBlocks) {
      if (placements && segment.rootNodeCount !== undefined) {
        const endNode = firstNode + segment.rootNodeCount + (joined && segment.rootNodeCount > 0 ? 1 : 0);
        placements.push({
          source: segment,
          ids,
          startLine,
          firstNode,
          endNode,
          mathOffset,
          mermaidOffset,
        });
        firstNode = endNode;
      } else {
        if (joined) output.push("\n");
        appendSegmentHTML(output, segment, startLine, ids, mathOffset, slots);
      }
      joined = true;
    }
    mathOffset += segment.mathCount;
    mermaidOffset += segment.mermaidCount;
  }
  return placements
    ? {
        segments: placements,
        hasMermaid,
        hasMath,
        get html() {
          return markdownRangeHTML(placements, 0, placements.length, slots);
        },
      }
    : { html: output.join(""), hasMermaid, hasMath };
}

export function markdownRangeHTML(
  segments: MarkdownDOMSegment[],
  start: number,
  end: number,
  slots?: PreviewMathSlots,
): string {
  const output: string[] = [];
  for (let i = start; i < end; i += 1) {
    const seg = segments[i]!;
    if (i > 0) output.push("\n");
    appendSegmentHTML(output, seg.source, seg.startLine, seg.ids, seg.mathOffset, slots);
  }
  return output.join("");
}
