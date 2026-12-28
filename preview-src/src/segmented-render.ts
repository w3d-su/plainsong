import type { PreviewFileKind, PreviewLineBreaks } from "./bridge";
import { tryFastMarkdownSegment } from "./fast-markdown";
import { createMathCache, type MathRenderCache, type PreviewMathSlots, WholeDocumentRequired } from "./math";
import { appendSegmentHTML, closedFrontmatterEnd, HeadingSlugAllocator, headingIDPrefix, type RenderedSegment, renderSegment, renderWholeDocument, SegmentBoundaryOpen } from "./pipeline";

export type SegmentCloser = { kind: "fence"; marker: "`" | "~" | "$"; size: number } | { kind: "html"; end: RegExp } | { kind: "jsx"; name: string };
export interface SegmentLimits { minimumLength: number; maximumLength: number; cutHashModulus: number; retryGrowth: number }
export interface MarkdownDOMSegment { source: RenderedSegment; headingIDs: string[]; startLine: number; firstNode: number; endNode: number; mathOffset: number; mermaidOffset: number }
export interface PreviewRender { html: string; segments?: MarkdownDOMSegment[]; hasMermaid: boolean; hasMath: boolean }

type SegmentOutcome = { kind: "rendered"; segment: RenderedSegment } | { kind: "open"; closer?: SegmentCloser } | { kind: "error"; esm: boolean } | { kind: "whole" };
type SegmentCache = { inner: Map<string, SegmentOutcome>; last: Map<string, SegmentOutcome> };
interface PlacedSegment { segment: RenderedSegment; startLine: number; endLine: number; offset: number; end: number }

const defaultLimits: SegmentLimits = { minimumLength: 2_048, maximumLength: 16_384, cutHashModulus: 4, retryGrowth: 2 };
const newCache = (): SegmentCache => ({ inner: new Map(), last: new Map() });
const noop = (): void => {};

export function closerForOpenNode(type: string, source: string, offset: number | undefined): SegmentCloser | undefined {
  if (offset === undefined) return undefined;
  const lineEnd = source.indexOf("\n", offset), line = source.slice(offset, lineEnd === -1 ? source.length : lineEnd).trimStart();
  if (type === "code" || type === "math") {
    const fence = /^(?:`{3,}|~{3,}|\${2,})/u.exec(line)?.[0];
    return fence ? { kind: "fence", marker: fence[0] as "`" | "~" | "$", size: fence.length } : undefined;
  }
  if (type !== "html") return undefined;
  const end = /^<(?:pre|script|style|textarea)(?:[\s>]|$)/iu.test(line) ? /<\/(?:pre|script|style|textarea)>/iu
    : line.startsWith("<!--") ? /--!?>/u : line.startsWith("<?") ? /\?>/u : line.startsWith("<![CDATA[") ? /\]\]>/u : /^<![A-Za-z]/u.test(line) ? />/u : undefined;
  return end ? { kind: "html", end } : undefined;
}

export function closerForUnclosedJsx(error: unknown): SegmentCloser | undefined {
  if (!(error instanceof Error) || (error as { ruleId?: unknown }).ruleId !== "end-tag-mismatch") return undefined;
  const name = /^Expected a closing tag for `<([^`>\s]*)/u.exec(error.message)?.[1];
  return name === undefined ? undefined : { kind: "jsx", name };
}

export function closeOffset(text: string, from: number, closer: SegmentCloser): number | undefined {
  const esc = (v: string) => v.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&");
  const pattern = closer.kind === "fence" ? new RegExp(`^ {0,3}${esc(closer.marker)}{${closer.size},}[ \\t]*$`, "gmu")
    : closer.kind === "html" ? new RegExp(closer.end.source, `${closer.end.flags}g`) : new RegExp(`</${esc(closer.name)}(?=[\\s/>]|$)`, "gmu");
  pattern.lastIndex = from;
  const match = pattern.exec(text);
  if (match === null) return undefined;
  const nl = text.indexOf("\n", match.index);
  return nl === -1 ? text.length : nl + 1;
}

export class SegmentedRenderer {
  private previous = newCache(); private current = newCache(); private readonly mathCache: MathRenderCache = createMathCache();
  private lastText?: string; private lastFrontmatterEnd = 0; private lastPlaced?: PlacedSegment[];
  private wholeNext?: "failed" | "required"; private checkedCandidates = ""; private requiredCandidates = "";
  private tail: Promise<void> = Promise.resolve();
  renderedSegmentCount = 0; assembledSegmentCount = 0;

  constructor(readonly fileKind: PreviewFileKind, private readonly limits: SegmentLimits = defaultLimits, readonly lineBreaks: PreviewLineBreaks = "standard") {}
  render(text: string, slots?: PreviewMathSlots): Promise<string> { return this.renderPreview(text, slots).then((r) => r.html); }
  renderPreview(text: string, slots?: PreviewMathSlots): Promise<PreviewRender> {
    const result = this.tail.then(() => this.renderNext(text, slots));
    this.tail = result.then(noop, noop); return result;
  }

  private async renderNext(text: string, slots?: PreviewMathSlots): Promise<PreviewRender> {
    this.renderedSegmentCount = 0; this.assembledSegmentCount = 0;
    const candidates = definitionCandidates(text);
    if (this.wholeNext === "failed" || (this.wholeNext === "required" && (candidates !== "" || this.requiredCandidates === "")) ||
      (candidates !== "" && candidates !== this.checkedCandidates)) { this.checkedCandidates = candidates; return this.renderWhole(text, candidates, slots); }
    let segments: PlacedSegment[] | undefined;
    try { segments = this.segments(text); } finally { this.previous = this.current; this.current = newCache(); }
    if (!segments) return this.renderWhole(text, candidates, slots);
    this.wholeNext = undefined; this.assembledSegmentCount = segments.length;
    return assemble(segments, slots);
  }

  private async renderWhole(text: string, candidates: string, slots?: PreviewMathSlots): Promise<PreviewRender> {
    this.wholeNext = "failed"; this.lastText = undefined; this.lastPlaced = undefined;
    const { html, requiresWhole } = await renderWholeDocument(this.fileKind, text, slots, this.lineBreaks, this.mathCache);
    this.wholeNext = requiresWhole ? "required" : undefined; this.requiredCandidates = candidates;
    return { html, hasMermaid: html.includes("language-mermaid") || html.includes("lang-mermaid"), hasMath: (slots?.html.length ?? 0) > 0 || html.includes("plainsong-math-") };
  }

  private cacheSlice(src: string, seg: PlacedSegment, isLast: boolean): void {
    this.current[isLast ? "last" : "inner"].set(src.slice(seg.offset, seg.end), { kind: "rendered", segment: seg.segment });
  }

  private segments(text: string): PlacedSegment[] | undefined {
    if (/\r(?!\n)/u.test(text)) return undefined;
    const frontmatterEnd = closedFrontmatterEnd(text) ?? 0;
    if (this.lastText === text && this.lastPlaced?.length) {
      for (let i = 0; i < this.lastPlaced.length; i += 1) this.cacheSlice(text, this.lastPlaced[i]!, i === this.lastPlaced.length - 1);
      return this.lastPlaced;
    }
    const { minimumLength, maximumLength, cutHashModulus, retryGrowth } = this.limits;
    const segments: PlacedSegment[] = [], prevText = this.lastText, prevPlaced = this.lastPlaced;
    let start = 0, startLine = 1, retryFrom = 0, delta = 0, resynced = false, importer: number | undefined, suffixMap: Map<number, number> | undefined;

    if (prevText !== undefined && prevPlaced && prevPlaced.length > 1 && frontmatterEnd === this.lastFrontmatterEnd) {
      const prefixDiff = commonAffix(prevText, text, false, 0), suffixSame = commonAffix(prevText, text, true, prefixDiff);
      delta = text.length - prevText.length;
      let p = 0;
      while (p < prevPlaced.length - 1 && prevPlaced[p]!.end < prefixDiff) {
        const seg = prevPlaced[p++]!;
        if (importer === undefined && seg.segment.importsBindings) importer = segments.length;
        segments.push(seg); this.cacheSlice(prevText, seg, false); start = seg.end; startLine = seg.endLine;
      }
      if (suffixSame > 2) {
        const suffixStartOld = prevText.length - suffixSame;
        for (let j = Math.max(p + 1, 1); j < prevPlaced.length; j += 1) {
          const seg = prevPlaced[j]!;
          if (seg.offset > suffixStartOld + 1 && !seg.segment.hasEsm) (suffixMap ??= new Map()).set(seg.offset + delta, j);
        }
      }
    }

    const place = (outcome: SegmentOutcome, end: number, endLine: number | undefined): boolean => {
      const esm = (outcome.kind === "rendered" && outcome.segment.hasEsm) || (outcome.kind === "error" && outcome.esm);
      if (importer !== undefined && esm) {
        const from = segments[importer]!, merged = this.outcome(text.slice(from.offset, end), endLine === undefined ? undefined : endLine - from.startLine + 1);
        if (merged.kind !== "rendered") return false;
        segments.length = importer; segments.push({ segment: merged.segment, startLine: from.startLine, endLine: endLine ?? from.startLine, offset: from.offset, end });
        return true;
      }
      if (outcome.kind !== "rendered") return false;
      if (importer === undefined && outcome.segment.importsBindings) importer = segments.length;
      segments.push({ segment: outcome.segment, startLine, endLine: endLine ?? startLine, offset: start, end });
      return true;
    };

    for (const cut of cuts(text, start, startLine, frontmatterEnd)) {
      const len = cut.offset - start;
      if (cut.offset < retryFrom || len < minimumLength || (len < maximumLength && cut.hash % cutHashModulus !== 0)) continue;
      const outcome = this.outcome(text.slice(start, cut.offset), cut.line - startLine + 1);
      if (outcome.kind === "open") {
        const retry = nextTry(text, start, cut.offset, outcome.closer, retryGrowth);
        if (retry === "whole") return undefined; if (retry === undefined) break;
        retryFrom = retry; continue;
      }
      if (!place(outcome, cut.offset, cut.line)) return undefined;
      start = cut.offset; startLine = cut.line; retryFrom = 0;

      const matchIndex = suffixMap?.get(start);
      if (matchIndex !== undefined && prevPlaced && prevText !== undefined && (importer === undefined || !prevPlaced.slice(matchIndex).some((s) => s.segment.hasEsm))) {
        const lineDelta = startLine - prevPlaced[matchIndex]!.startLine;
        for (let j = matchIndex; j < prevPlaced.length; j += 1) {
          const old = prevPlaced[j]!;
          segments.push({ segment: old.segment, startLine: old.startLine + lineDelta, endLine: old.endLine + lineDelta, offset: old.offset + delta, end: old.end + delta });
          this.cacheSlice(prevText, old, j === prevPlaced.length - 1);
        }
        resynced = true; break;
      }
    }

    if (!resynced && (!segments.length || !place(this.outcome(text.slice(start), undefined), text.length, undefined))) return undefined;
    this.lastText = text; this.lastFrontmatterEnd = frontmatterEnd; this.lastPlaced = segments;
    return segments;
  }

  private outcome(text: string, nextSegmentLine: number | undefined): SegmentOutcome {
    const cache = nextSegmentLine === undefined ? "last" : "inner";
    let res = this.current[cache].get(text) ?? this.previous[cache].get(text);
    if (res === undefined) { this.renderedSegmentCount += 1; res = renderOutcome(this.fileKind, text, nextSegmentLine, this.lineBreaks, this.mathCache); }
    this.current[cache].set(text, res); return res;
  }
}

function commonAffix(a: string, b: string, fromEnd: boolean, prefix: number): number {
  const max = Math.min(a.length - prefix, b.length - prefix);
  let n = 0;
  if (fromEnd) {
    while (n + 512 <= max && a.slice(a.length - n - 512, a.length - n) === b.slice(b.length - n - 512, b.length - n)) n += 512;
    while (n < max && a.charCodeAt(a.length - 1 - n) === b.charCodeAt(b.length - 1 - n)) n += 1;
  } else {
    while (n + 512 <= max && a.slice(n, n + 512) === b.slice(n, n + 512)) n += 512;
    while (n < max && a.charCodeAt(n) === b.charCodeAt(n)) n += 1;
  }
  return n;
}

function renderOutcome(fileKind: PreviewFileKind, text: string, nextSegmentLine: number | undefined, lineBreaks: PreviewLineBreaks, mathCache: MathRenderCache): SegmentOutcome {
  if (fileKind === "md") { const fast = tryFastMarkdownSegment(text, lineBreaks, mathCache); if (fast) return { kind: "rendered", segment: fast }; }
  try { return { kind: "rendered", segment: renderSegment(fileKind, text, nextSegmentLine, lineBreaks, mathCache) }; }
  catch (error) {
    if (error instanceof WholeDocumentRequired) return { kind: "whole" };
    if (error instanceof SegmentBoundaryOpen) return { kind: "open", closer: error.closer };
    const line = (error as { line?: unknown }).line;
    if (nextSegmentLine !== undefined && (typeof line !== "number" || line >= nextSegmentLine)) return { kind: "open", closer: closerForUnclosedJsx(error) };
    return { kind: "error", esm: (error as { source?: unknown }).source === "micromark-extension-mdxjs-esm" };
  }
}

function nextTry(text: string, start: number, cutOffset: number, closer: SegmentCloser | undefined, growth: number): number | "whole" | undefined {
  const grown = start + (cutOffset - start) * growth;
  if (!closer) return grown - start > (text.length - start) / 2 ? undefined : grown;
  const close = closeOffset(text, cutOffset, closer);
  return close === undefined ? (closer.kind === "jsx" ? "whole" : undefined) : Math.max(grown, close);
}

function assemble(segments: PlacedSegment[], slots?: PreviewMathSlots): PreviewRender {
  const canPlace = segments.every(({ segment }) => segment.rootNodeCount !== undefined) && !segments.some(({ segment }, idx) => idx > 0 && segment.hasBlocks && segment.rootNodeCount === 0);
  const placements: MarkdownDOMSegment[] | undefined = canPlace ? [] : undefined, output: string[] = [], slugs = new HeadingSlugAllocator();
  let mathOffset = 0, mermaidOffset = 0, firstNode = 0, joined = false, hasMermaid = false, hasMath = false;
  for (const { segment, startLine } of segments) {
    const ids = segment.headingSlugs.map((base) => headingIDPrefix + slugs.next(base));
    hasMermaid ||= segment.hasMermaid; hasMath ||= segment.mathCount > 0;
    if (segment.hasBlocks) {
      if (placements && segment.rootNodeCount !== undefined) {
        const endNode = firstNode + segment.rootNodeCount + (joined && segment.rootNodeCount > 0 ? 1 : 0);
        placements.push({ source: segment, headingIDs: ids, startLine, firstNode, endNode, mathOffset, mermaidOffset });
        firstNode = endNode;
      } else { if (joined) output.push("\n"); appendSegmentHTML(output, segment, startLine, ids, mathOffset, slots); }
      joined = true;
    }
    mathOffset += segment.mathCount;
    if (segment.hasMermaid) mermaidOffset += countMermaidInSegment(segment);
  }
  return placements ? { segments: placements, hasMermaid, hasMath, get html() { return markdownRangeHTML(placements, 0, placements.length, slots); } } : { html: output.join(""), hasMermaid, hasMath };
}

function countMermaidInSegment(segment: RenderedSegment): number {
  let count = 0;
  for (let i = 0; i < segment.pieces.length; i += 3) {
    for (let chunk = segment.pieces[i]!, pos = 0;;) {
      const a = chunk.indexOf("language-mermaid", pos), b = chunk.indexOf("lang-mermaid", pos), hit = a === -1 ? b : b === -1 ? a : Math.min(a, b);
      if (hit === -1) break; count += 1; pos = hit + 12;
    }
  }
  return count;
}

export function markdownRangeHTML(segments: MarkdownDOMSegment[], start: number, end: number, slots?: PreviewMathSlots): string {
  const output: string[] = [];
  for (let i = start; i < end; i += 1) { const seg = segments[i]!; if (i > 0) output.push("\n"); appendSegmentHTML(output, seg.source, seg.startLine, seg.headingIDs, seg.mathOffset, slots); }
  return output.join("");
}

const definitionLine = /^[ \t]*(?:>[ \t]*)*(?:(?:[-+*]|\d{1,9}[.)])[ \t]+)?\[[^\]\n]*\]:/gmu;
const definitionCandidates = (text: string): string => (!text.includes("]:") ? "" : text.match(definitionLine)?.join("\n") ?? "");

function* cuts(text: string, fromOffset: number, fromLine: number, firstOffset: number) {
  let start = fromOffset, line = fromLine, prevBlank = fromOffset > 0;
  while (start < text.length) {
    const nl = text.indexOf("\n", start), end = nl === -1 ? text.length : nl;
    if (prevBlank && start >= firstOffset && start > fromOffset && startsSegment(text, start)) yield { offset: start, line, hash: lineHash(text, start, end) };
    let blank = true;
    for (let i = start; i < end; i += 1) { const c = text.charCodeAt(i); if (c !== 0x20 && c !== 0x09 && c !== 0x0d) { blank = false; break; } }
    prevBlank = blank; if (nl === -1) break;
    start = nl + 1; line += 1;
  }
}

function startsSegment(text: string, start: number): boolean {
  const c = text.charCodeAt(start);
  if (c === 0x20 || c === 0x09 || c === 0x0a || c === 0x0d || c === 0x2a || c === 0x2b || c === 0x2d || c === 0xfeff) return false;
  let i = start;
  while (i < text.length && i - start < 9) { const d = text.charCodeAt(i); if (d < 0x30 || d > 0x39) break; i += 1; }
  return i === start || (text.charCodeAt(i) !== 0x2e && text.charCodeAt(i) !== 0x29);
}

function lineHash(text: string, start: number, end: number): number {
  let hash = 0x811c9dc5;
  for (let i = start, limit = Math.min(end, start + 64); i < limit; i += 1) hash = Math.imul(hash ^ text.charCodeAt(i), 0x01000193);
  return hash >>> 0;
}
