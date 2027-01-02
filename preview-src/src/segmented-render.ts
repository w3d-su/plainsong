import type { PreviewFileKind } from "./bridge";
import { type KnownLabels, labelsDefined, likelyFootnotes, type UsedLabels } from "./document-labels";
import { tryFastMarkdownSegment } from "./fast-markdown";
import type { PreviewLineBreaks } from "./line-breaks";
import { createMathCache, type MathRenderCache, type PreviewMathSlots, WholeDocumentRequired } from "./math";
import {
  closedFrontmatterEnd,
  renderFootnoteSection,
  renderSegment,
  renderWholeDocument,
  SegmentBoundaryOpen,
} from "./pipeline";
import { assemble, type PreviewRender, type RenderedSegment } from "./segment-assembly";
import { closeOffset, closerForUnclosedJsx, type SegmentCloser } from "./segment-closers";
import { cuts, startsSegment } from "./segment-cuts";

export interface SegmentLimits {
  minimumLength: number;
  maximumLength: number;
  cutHashModulus: number;
  retryGrowth: number;
}
/** What rendering one segment showed. */
type SegmentOutcome =
  | { kind: "rendered"; segment: RenderedSegment }
  /** A construct continues past the cut; `closer` says how it ends, when that is known. */
  | { kind: "open"; closer?: SegmentCloser }
  /** The segment does not parse. `esm`: the error is in ESM, which parses differently after
   * the imports of earlier segments. */
  | { kind: "error"; esm: boolean }
  | { kind: "whole" };
type SegmentCache = { inner: Map<string, SegmentOutcome>; last: Map<string, SegmentOutcome> };
interface PlacedSegment {
  segment: RenderedSegment;
  key: string;
  startLine: number;
  endLine: number;
  offset: number;
  end: number;
}

// About 2-4 KB per segment: one segment re-renders in a few milliseconds, and a 1 MiB
// document has a few hundred, so per-segment overhead stays small.
const defaultLimits: SegmentLimits = {
  minimumLength: 2_048,
  maximumLength: 16_384,
  cutHashModulus: 4,
  retryGrowth: 2,
};
const newCache = (): SegmentCache => ({ inner: new Map(), last: new Map() });
const noop = (): void => {};

export class SegmentedRenderer {
  private previous = newCache();
  private current = newCache();
  private readonly mathCache: MathRenderCache = createMathCache();
  private lastText?: string;
  private lastFrontmatterEnd = 0;
  private lastPlaced?: PlacedSegment[];
  private lastFailed = false;
  private tail: Promise<void> = Promise.resolve();
  /** The document's link definitions, first one per label, and its footnote labels. A segment is
   * rendered and cached with those it may refer to. */
  private known?: KnownLabels;
  private footnotes?: { key: string; segment?: RenderedSegment };
  /** Segments the last `render` call ran through the pipeline (cache misses). */
  renderedSegmentCount = 0;
  /** Segments the last `render` call assembled, or 0 after a whole-document render. */
  assembledSegmentCount = 0;

  constructor(
    readonly fileKind: PreviewFileKind,
    private readonly limits: SegmentLimits = defaultLimits,
    /** Part of every cached segment's HTML: a different setting needs a new renderer. */
    readonly lineBreaks: PreviewLineBreaks = "standard",
  ) {}
  /** Equal to the whole render. With `slots`, the bridge receives math markup separately. */
  render(text: string, slots?: PreviewMathSlots): Promise<string> {
    return this.renderPreview(text, slots).then((r) => r.html);
  }
  renderPreview(text: string, slots?: PreviewMathSlots): Promise<PreviewRender> {
    // One at a time, in the order of the calls.
    const result = this.tail.then(() => this.renderNext(text, slots));
    this.tail = result.then(noop, noop);
    return result;
  }

  private async renderNext(text: string, slots?: PreviewMathSlots): Promise<PreviewRender> {
    this.renderedSegmentCount = 0;
    this.assembledSegmentCount = 0;
    if (this.lastFailed) return this.renderWhole(text, slots);
    let segments: PlacedSegment[] | undefined;
    this.known ??= likelyFootnotes(text);
    try {
      segments = this.segments(text);
      const found = segments && labelsDefined(segments.map(({ segment }) => segment));
      if (found && found.json !== this.known.json) {
        // Where definitions stand does not depend on what they define, so one more pass settles it.
        this.known = found;
        this.lastText = undefined;
        segments = this.segments(text);
      }
    } finally {
      this.previous = this.current;
      this.current = newCache();
    }
    const calls = segments?.flatMap(({ segment }) => segment.footnoteRefs ?? []),
      section = calls?.length ? this.footnoteSection(text, segments!, calls) : undefined;
    if (!segments || (calls?.length && !section)) return this.renderWhole(text, slots);
    this.assembledSegmentCount = segments.length;
    return assemble(section ? [...segments, section] : segments, slots);
  }

  /** The section that lists the footnotes, or undefined when it does not render on its own. */
  private footnoteSection(
    documentText: string,
    segments: PlacedSegment[],
    calls: string[],
  ): Pick<PlacedSegment, "segment" | "startLine"> | undefined {
    const lines: number[] = [];
    let text = "";
    for (const { segment, startLine, end } of segments)
      for (const note of segment.footnotes ?? []) {
        // An empty block of the kind that follows it in the document ends each definition.
        const kind = documentText[end] === ">" ? "container" : "leaf",
          following = end === documentText.length ? undefined : kind,
          next = note.next ?? following;
        const source = note.text + (next === "container" ? ">\n" : next === "leaf" ? "***\n" : "");
        for (let i = 0, count = source.split("\n").length - (next ? 1 : 0); i < count; i += 1)
          lines.push(startLine + note.line - 1 + i);
        text += source;
      }
    const startLine = lines[0]!,
      relative = lines.map((line) => line - startLine + 1),
      { definitions } = this.known!.usedIn(text),
      key = JSON.stringify([text, calls, relative, definitions]);
    if (this.footnotes?.key !== key) {
      let segment: RenderedSegment | undefined;
      try {
        segment = renderFootnoteSection(
          this.fileKind,
          text,
          calls,
          this.lineBreaks,
          this.mathCache,
          definitions,
        );
        // The definitions were rendered as if they followed each other.
        const { pieces } = segment;
        for (let i = 1; i < pieces.length; i += 3)
          if (pieces[i] === "L") pieces[i + 1] = String(relative[Number(pieces[i + 1]) - 1] ?? relative.at(-1));
      } catch {
        segment = undefined;
      }
      this.footnotes = { key, segment };
    }
    return this.footnotes.segment && { segment: this.footnotes.segment, startLine };
  }

  private async renderWhole(text: string, slots?: PreviewMathSlots): Promise<PreviewRender> {
    // Stays set when the render throws: a document that does not parse renders whole until
    // it does, instead of parsing as segments and then again as a whole for its error.
    this.lastFailed = true;
    this.lastText = undefined;
    this.lastPlaced = undefined;
    const html = renderWholeDocument(this.fileKind, text, slots, this.lineBreaks, this.mathCache);
    this.lastFailed = false;
    return {
      html,
      hasMermaid: html.includes("language-mermaid") || html.includes("lang-mermaid"),
      hasMath: (slots?.html.length ?? 0) > 0 || html.includes("plainsong-math-"),
    };
  }

  private keep(seg: PlacedSegment, isLast: boolean): void {
    this.current[isLast ? "last" : "inner"].set(seg.key, { kind: "rendered", segment: seg.segment });
  }

  /** Segments of `text` in order, or undefined when the whole text is one segment or only a
   * whole-document render is exact. */
  private segments(text: string): PlacedSegment[] | undefined {
    // micromark counts a lone CR as a line ending; the scanner below counts LF only.
    if (/\r(?!\n)/u.test(text)) return undefined;
    // A cut inside frontmatter would split it. The first segment holds the closing fence,
    // so remarkClosedFrontmatter reads it there as it does in the whole document; later
    // segments never start with `-` or a BOM, so it reads none in them.
    const frontmatterEnd = closedFrontmatterEnd(text) ?? 0;
    if (this.lastText === text && this.lastPlaced?.length) {
      for (let i = 0; i < this.lastPlaced.length; i += 1)
        this.keep(this.lastPlaced[i]!, i === this.lastPlaced.length - 1);
      return this.lastPlaced;
    }
    const { minimumLength, maximumLength, cutHashModulus, retryGrowth } = this.limits;
    const segments: PlacedSegment[] = [],
      prevText = this.lastText,
      prevPlaced = this.lastPlaced;
    let start = 0,
      startLine = 1,
      retryFrom = 0,
      delta = 0,
      resynced = false,
      importer: number | undefined,
      suffixMap: Map<number, number> | undefined;

    if (
      prevText !== undefined &&
      prevPlaced &&
      prevPlaced.length > 1 &&
      frontmatterEnd === this.lastFrontmatterEnd
    ) {
      const prefixDiff = commonAffix(prevText, text, false, 0),
        suffixSame = commonAffix(prevText, text, true, prefixDiff);
      delta = text.length - prevText.length;
      let p = 0;
      while (p < prevPlaced.length - 1 && prevPlaced[p]!.end < prefixDiff) {
        // An edit later in the next line can make it a list item (`2` to `2.`), which may belong
        // to a list in this segment.
        if (!startsSegment(text, prevPlaced[p]!.end)) break;
        const seg = prevPlaced[p++]!;
        if (importer === undefined && seg.segment.importsBindings) importer = segments.length;
        segments.push(seg);
        this.keep(seg, false);
        start = seg.end;
        startLine = seg.endLine;
      }
      if (suffixSame > 2) {
        const suffixStartOld = prevText.length - suffixSame;
        for (let j = Math.max(p + 1, 1); j < prevPlaced.length; j += 1) {
          const seg = prevPlaced[j]!;
          if (seg.offset > suffixStartOld + 1 && !seg.segment.hasEsm)
            (suffixMap ??= new Map()).set(seg.offset + delta, j);
        }
      }
    }

    // Places text[start, end), ending before document line `endLine` (none for the last).
    const place = (
      [outcome, key]: [SegmentOutcome, string],
      end: number,
      endLine: number | undefined,
    ): boolean => {
      const esm =
        (outcome.kind === "rendered" && outcome.segment.hasEsm) || (outcome.kind === "error" && outcome.esm);
      if (importer !== undefined && esm) {
        const from = segments[importer]!;
        const [merged, mergedKey] = this.outcome(
          text.slice(from.offset, end),
          endLine === undefined ? undefined : endLine - from.startLine + 1,
        );
        if (merged.kind !== "rendered") return false;
        segments.length = importer;
        segments.push({
          segment: merged.segment,
          key: mergedKey,
          startLine: from.startLine,
          endLine: endLine ?? from.startLine,
          offset: from.offset,
          end,
        });
        return true;
      }
      if (outcome.kind !== "rendered") return false;
      if (importer === undefined && outcome.segment.importsBindings) importer = segments.length;
      segments.push({
        segment: outcome.segment,
        key,
        startLine,
        endLine: endLine ?? startLine,
        offset: start,
        end,
      });
      return true;
    };

    for (const cut of cuts(text, start, startLine, frontmatterEnd)) {
      const len = cut.offset - start;
      if (
        cut.offset < retryFrom ||
        len < minimumLength ||
        (len < maximumLength && cut.hash % cutHashModulus !== 0)
      )
        continue;
      const rendered = this.outcome(text.slice(start, cut.offset), cut.line - startLine + 1),
        outcome = rendered[0];
      if (outcome.kind === "open") {
        const retry = nextTry(text, start, cut.offset, outcome.closer, retryGrowth);
        if (retry === "whole") return undefined;
        if (retry === undefined) break;
        retryFrom = retry;
        continue;
      }
      if (!place(rendered, cut.offset, cut.line)) return undefined;
      start = cut.offset;
      startLine = cut.line;
      retryFrom = 0;

      const matchIndex = suffixMap?.get(start);
      if (
        matchIndex !== undefined &&
        prevPlaced &&
        prevText !== undefined &&
        (importer === undefined || !prevPlaced.slice(matchIndex).some((s) => s.segment.hasEsm))
      ) {
        const lineDelta = startLine - prevPlaced[matchIndex]!.startLine;
        for (let j = matchIndex; j < prevPlaced.length; j += 1) {
          const old = prevPlaced[j]!;
          segments.push({
            segment: old.segment,
            key: old.key,
            startLine: old.startLine + lineDelta,
            endLine: old.endLine + lineDelta,
            offset: old.offset + delta,
            end: old.end + delta,
          });
          this.keep(old, j === prevPlaced.length - 1);
        }
        resynced = true;
        break;
      }
    }

    if (
      !resynced &&
      (!segments.length || !place(this.outcome(text.slice(start), undefined), text.length, undefined))
    )
      return undefined;
    this.lastText = text;
    this.lastFrontmatterEnd = frontmatterEnd;
    this.lastPlaced = segments;
    return segments;
  }

  private outcome(text: string, nextSegmentLine: number | undefined): [SegmentOutcome, string] {
    const used = this.known!.usedIn(text),
      key = used.definitions.length || used.footnotes.length ? `${text}\0${JSON.stringify(used)}` : text;
    const cache = nextSegmentLine === undefined ? "last" : "inner";
    let res = this.current[cache].get(key) ?? this.previous[cache].get(key);
    if (res === undefined) {
      this.renderedSegmentCount += 1;
      res = renderOutcome(this.fileKind, text, nextSegmentLine, this.lineBreaks, this.mathCache, used);
    }
    this.current[cache].set(key, res);
    return [res, key];
  }
}

function commonAffix(a: string, b: string, fromEnd: boolean, prefix: number): number {
  const max = Math.min(a.length - prefix, b.length - prefix);
  let n = 0;
  if (fromEnd) {
    while (
      n + 512 <= max &&
      a.slice(a.length - n - 512, a.length - n) === b.slice(b.length - n - 512, b.length - n)
    )
      n += 512;
    while (n < max && a.charCodeAt(a.length - 1 - n) === b.charCodeAt(b.length - 1 - n)) n += 1;
  } else {
    while (n + 512 <= max && a.slice(n, n + 512) === b.slice(n, n + 512)) n += 512;
    while (n < max && a.charCodeAt(n) === b.charCodeAt(n)) n += 1;
  }
  return n;
}

function renderOutcome(
  fileKind: PreviewFileKind,
  text: string,
  nextSegmentLine: number | undefined,
  lineBreaks: PreviewLineBreaks,
  mathCache: MathRenderCache,
  { definitions, footnotes }: UsedLabels,
): SegmentOutcome {
  if (!definitions.length && !footnotes.length) {
    const fast = tryFastMarkdownSegment(text, lineBreaks, mathCache, fileKind);
    if (fast) return { kind: "rendered", segment: fast };
  }
  try {
    return {
      kind: "rendered",
      segment: renderSegment(fileKind, text, nextSegmentLine, lineBreaks, mathCache, definitions, footnotes),
    };
  } catch (error) {
    if (error instanceof WholeDocumentRequired) return { kind: "whole" };
    if (error instanceof SegmentBoundaryOpen) return { kind: "open", closer: error.closer };
    // An MDX error placed at the sentinel's line or later, or with no place, comes from
    // reaching the end of the text: the construct may close in a later segment. One placed
    // before it is in the segment itself.
    const line = (error as { line?: unknown }).line;
    if (nextSegmentLine !== undefined && (typeof line !== "number" || line >= nextSegmentLine))
      return { kind: "open", closer: closerForUnclosedJsx(error) };
    return { kind: "error", esm: (error as { source?: unknown }).source === "micromark-extension-mdxjs-esm" };
  }
}

/**
 * Where the next try from `start` may cut after the cut at `cutOffset` came back open: past
 * the line that closes the open construct and `growth` times as long as the open segment.
 * Undefined: no later cut from `start` is worth a try, and the rest is the last segment.
 * "whole": the MDX element never closes, so the document does not parse.
 */
function nextTry(
  text: string,
  start: number,
  cutOffset: number,
  closer: SegmentCloser | undefined,
  growth: number,
): number | "whole" | undefined {
  const grown = start + (cutOffset - start) * growth;
  if (!closer) return grown - start > (text.length - start) / 2 ? undefined : grown;
  const close = closeOffset(text, cutOffset, closer);
  return close === undefined ? (closer.kind === "jsx" ? "whole" : undefined) : Math.max(grown, close);
}
