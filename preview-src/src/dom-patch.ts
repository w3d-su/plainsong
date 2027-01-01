import morphdom from "morphdom";
import { highlightCodeBlocks } from "./code-highlight";
import { MathDOMPatch, type PreviewMathSlots } from "./math";
import type { MermaidRenderCoordinator } from "./mermaid";
import {
  collectPendingMermaidWrapper,
  prepareMermaidBlocks,
  renderPendingMermaidBlocks,
  shouldUpdatePreviewChildren,
  shouldUpdatePreviewElement,
} from "./mermaid-dom";
import { type MarkdownDOMSegment, markdownRangeHTML } from "./segment-assembly";

export interface SegmentPatchResult {
  patched: boolean;
  mermaidPatch?: Promise<void>;
  changedNodes: boolean;
  oldStartLine: number;
  oldStopLine: number;
  insertedElements: Element[];
  suffixDelta: number;
  /** False with a footnote section, which stands last whatever its lines are. */
  linesInOrder: boolean;
}

const unpatched: SegmentPatchResult = {
  patched: false,
  changedNodes: false,
  oldStartLine: 0,
  oldStopLine: 0,
  insertedElements: [],
  suffixDelta: 0,
  linesInOrder: true,
};

const morphOptions = (math: MathDOMPatch, pending: Set<HTMLElement>, childrenOnly = false) => ({
  childrenOnly,
  onBeforeElUpdated: shouldUpdatePreviewElement,
  onBeforeElChildrenUpdated: (l: Element, n: Element) =>
    math.updateChildren(l, n) && shouldUpdatePreviewChildren(l, n),
  onElUpdated: (el: Element) => collectPendingMermaidWrapper(el, pending),
  onNodeAdded: (node: Node) => {
    math.added(node);
    collectPendingMermaidWrapper(node, pending);
  },
});

/** Unified incremental segment-range DOM patcher supporting MD, MDX, Math, and Mermaid. */
export function patchMarkdownSegments(
  root: HTMLElement,
  previous: MarkdownDOMSegment[],
  segments: MarkdownDOMSegment[],
  parse: (html: string) => HTMLElement,
  coordinator?: MermaidRenderCoordinator,
  slots?: PreviewMathSlots,
  shiftCachedSuffix?: (oldStopLine: number, delta: number, hasMath: boolean) => boolean,
): SegmentPatchResult {
  if (!previous.length || !segments.length) return unpatched;
  const nodeCount = previous[previous.length - 1]!.endNode;
  if (nodeCount !== root.childNodes.length) return unpatched;

  const limit = Math.min(previous.length, segments.length);
  let prefix = 0,
    oldEnd = previous.length,
    newEnd = segments.length;
  while (
    prefix < limit &&
    previous[prefix]!.startLine === segments[prefix]!.startLine &&
    previous[prefix]!.mathOffset === segments[prefix]!.mathOffset &&
    previous[prefix]!.mermaidOffset === segments[prefix]!.mermaidOffset &&
    matchesSegment(previous[prefix]!, segments[prefix]!)
  )
    prefix += 1;

  const suffixDelta = segments[newEnd - 1]!.startLine - previous[oldEnd - 1]!.startLine;
  const mathDelta = segments[newEnd - 1]!.mathOffset - previous[oldEnd - 1]!.mathOffset;
  const mermaidDelta = segments[newEnd - 1]!.mermaidOffset - previous[oldEnd - 1]!.mermaidOffset;
  while (
    oldEnd > prefix &&
    newEnd > prefix &&
    segments[newEnd - 1]!.startLine - previous[oldEnd - 1]!.startLine === suffixDelta &&
    segments[newEnd - 1]!.mathOffset - previous[oldEnd - 1]!.mathOffset === mathDelta &&
    segments[newEnd - 1]!.mermaidOffset - previous[oldEnd - 1]!.mermaidOffset === mermaidDelta &&
    matchesSegment(previous[oldEnd - 1]!, segments[newEnd - 1]!)
  ) {
    oldEnd -= 1;
    newEnd -= 1;
  }
  if (mermaidDelta !== 0 || (prefix === 0 && oldEnd === previous.length)) return unpatched;

  const linesInOrder =
    !previous[previous.length - 1]!.source.isFootnoteSection &&
    !segments[segments.length - 1]!.source.isFootnoteSection;
  const stop = root.childNodes[previous[oldEnd]?.firstNode ?? nodeCount] ?? null;
  let live: ChildNode | null = root.childNodes[previous[prefix]?.firstNode ?? nodeCount] ?? null;
  const changedNodes = prefix !== oldEnd || prefix !== newEnd,
    insertedElements: Element[] = [];
  let mermaidPatch: Promise<void> | undefined;

  if (changedNodes) {
    const incoming = parse(markdownRangeHTML(segments, prefix, newEnd, slots)),
      math = new MathDOMPatch(incoming, slots);
    const descriptors = coordinator
      ? prepareMermaidBlocks(incoming, coordinator, segments[prefix]?.mermaidOffset ?? 0)
      : [];
    const pendingWrappers = new Set<HTMLElement>(),
      opts = morphOptions(math, pendingWrappers);
    const recordInserted = (node: Node): void => {
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      insertedElements.push(node as Element);
      walkSubtree(node as Element, (el) => {
        math.added(el);
        collectPendingMermaidWrapper(el, pendingWrappers);
      });
    };
    for (const node of Array.from(incoming.childNodes)) {
      if (live === stop || live === null) {
        root.insertBefore(node, stop);
        recordInserted(node);
      } else {
        const sibling: ChildNode | null = live.nextSibling;
        if (live.nodeName === node.nodeName && live.nodeType === Node.ELEMENT_NODE) {
          morphdom(live, node, opts);
          insertedElements.push(live as Element);
        } else {
          live.replaceWith(node);
          recordInserted(node);
        }
        live = sibling;
      }
    }
    while (live && live !== stop) {
      const sibling: ChildNode | null = live.nextSibling;
      live.remove();
      live = sibling;
    }
    math.finish();
    for (const el of insertedElements) highlightCodeBlocks(el);
    if (coordinator && pendingWrappers.size > 0)
      mermaidPatch = renderPendingMermaidBlocks(root, pendingWrappers, descriptors, coordinator);
  }

  const oldStartLine = previous[prefix]?.startLine ?? Number.POSITIVE_INFINITY,
    oldStopLine = previous[oldEnd]?.startLine ?? Number.POSITIVE_INFINITY;
  const suffixHasMath =
    mathDelta !== 0 ||
    previous[previous.length - 1]!.mathOffset > (previous[oldEnd]?.mathOffset ?? 0) ||
    previous[previous.length - 1]!.source.mathCount > 0;
  if (
    stop &&
    (suffixDelta !== 0 || mathDelta !== 0) &&
    !(mathDelta === 0 && linesInOrder && shiftCachedSuffix?.(oldStopLine, suffixDelta, suffixHasMath))
  ) {
    shiftSuffixAttributes(stop, suffixDelta, mathDelta);
  }
  for (const input of root.getElementsByTagName("input"))
    if (input.checked !== input.defaultChecked) input.checked = input.defaultChecked;
  return {
    patched: true,
    mermaidPatch,
    changedNodes,
    oldStartLine,
    oldStopLine,
    insertedElements,
    suffixDelta,
    linesInOrder,
  };
}

export function patchPreviewRoot(
  liveRoot: HTMLElement,
  nextRoot: HTMLElement,
  coord: MermaidRenderCoordinator,
  slots?: PreviewMathSlots,
): Promise<void> {
  const math = new MathDOMPatch(nextRoot, slots),
    descriptors = prepareMermaidBlocks(nextRoot, coord),
    pending = new Set<HTMLElement>();
  morphdom(liveRoot, nextRoot, morphOptions(math, pending, true));
  math.finish();
  return renderPendingMermaidBlocks(liveRoot, pending, descriptors, coord);
}

const matchesSegment = (a: MarkdownDOMSegment, b: MarkdownDOMSegment): boolean =>
  a.source === b.source &&
  a.ids.length === b.ids.length &&
  a.ids.every((id, i) => id === b.ids[i]) &&
  (a.firstNode === 0) === (b.firstNode === 0);

function shiftSuffixAttributes(start: ChildNode, lineDelta: number, mathDelta: number): void {
  for (let node: ChildNode | null = start; node; node = node.nextSibling) {
    if (!(node instanceof Element)) continue;
    for (const element of [
      node,
      ...node.querySelectorAll("[data-line], [data-line-end], [data-math-index]"),
    ]) {
      shiftAttribute(element, "data-line", lineDelta);
      shiftAttribute(element, "data-line-end", lineDelta);
      shiftAttribute(element, "data-math-index", mathDelta);
    }
  }
}

function shiftAttribute(element: Element, name: string, delta: number): void {
  const value = delta === 0 ? null : element.getAttribute(name);
  if (value !== null) element.setAttribute(name, String(Number(value) + delta));
}

function walkSubtree(root: Element, fn: (el: Element) => void): void {
  fn(root);
  for (let c = root.firstElementChild; c; c = c.nextElementSibling) walkSubtree(c, fn);
}
