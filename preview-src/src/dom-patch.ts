import morphdom from "morphdom";
import { highlightCodeBlocks } from "./code-highlight";
import { MathDOMPatch, type PreviewMathSlots } from "./math";
import {
  collectPendingMermaidWrapper,
  type MermaidRenderCoordinator,
  prepareMermaidBlocks,
  renderPendingMermaidBlocks,
  shouldUpdatePreviewChildren,
  shouldUpdatePreviewElement,
} from "./mermaid";
import { type MarkdownDOMSegment, markdownRangeHTML } from "./segmented-render";

const containerTags = new Set([
  "UL", "OL", "LI", "BLOCKQUOTE", "TABLE", "THEAD", "TBODY", "TR",
  "DIV", "SECTION", "DETAILS", "ARTICLE", "ASIDE", "DL", "DD", "FIGURE", "HEADER", "FOOTER",
]);

export interface SegmentPatchResult {
  patched: boolean;
  mermaidPatch?: Promise<void>;
  changedNodes: boolean;
  oldStartLine: number;
  oldStopLine: number;
  insertedElements: Element[];
  suffixDelta: number;
}

const unpatched: SegmentPatchResult = {
  patched: false, changedNodes: false, oldStartLine: 0, oldStopLine: 0, insertedElements: [], suffixDelta: 0,
};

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
  let prefix = 0;
  while (prefix < limit &&
    previous[prefix]!.startLine === segments[prefix]!.startLine &&
    previous[prefix]!.mathOffset === segments[prefix]!.mathOffset &&
    previous[prefix]!.mermaidOffset === segments[prefix]!.mermaidOffset &&
    matchesSegment(previous[prefix]!, segments[prefix]!)) {
    prefix += 1;
  }

  let oldEnd = previous.length;
  let newEnd = segments.length;
  const suffixDelta = segments[newEnd - 1]!.startLine - previous[oldEnd - 1]!.startLine;
  const mathDelta = segments[newEnd - 1]!.mathOffset - previous[oldEnd - 1]!.mathOffset;
  const mermaidDelta = segments[newEnd - 1]!.mermaidOffset - previous[oldEnd - 1]!.mermaidOffset;
  while (oldEnd > prefix && newEnd > prefix &&
    segments[newEnd - 1]!.startLine - previous[oldEnd - 1]!.startLine === suffixDelta &&
    segments[newEnd - 1]!.mathOffset - previous[oldEnd - 1]!.mathOffset === mathDelta &&
    segments[newEnd - 1]!.mermaidOffset - previous[oldEnd - 1]!.mermaidOffset === mermaidDelta &&
    matchesSegment(previous[oldEnd - 1]!, segments[newEnd - 1]!)) {
    oldEnd -= 1;
    newEnd -= 1;
  }
  if (mermaidDelta !== 0 || (prefix === 0 && oldEnd === previous.length)) return unpatched;

  const stop = root.childNodes[previous[oldEnd]?.firstNode ?? nodeCount] ?? null;
  let live: ChildNode | null = root.childNodes[previous[prefix]?.firstNode ?? nodeCount] ?? null;
  const changedNodes = prefix !== oldEnd || prefix !== newEnd;
  const insertedElements: Element[] = [];
  let mermaidPatch: Promise<void> | undefined;

  if (changedNodes) {
    const incoming = parse(markdownRangeHTML(segments, prefix, newEnd, slots));
    const math = new MathDOMPatch(incoming, slots);
    const descriptors = coordinator ? prepareMermaidBlocks(incoming, coordinator, segments[prefix]?.mermaidOffset ?? 0) : [];
    const pendingWrappers = new Set<HTMLElement>();

    for (const node of Array.from(incoming.childNodes)) {
      if (live === stop || live === null) {
        root.insertBefore(node, stop);
        if (node.nodeType === Node.ELEMENT_NODE) {
          insertedElements.push(node as Element);
          walkSubtree(node as Element, (el) => { math.added(el); collectPendingMermaidWrapper(el, pendingWrappers); });
        }
      } else {
        const sibling: ChildNode | null = live.nextSibling;
        if (live.nodeName === node.nodeName && live.nodeType === Node.ELEMENT_NODE) {
          morphdom(live, node, {
            onBeforeElUpdated: shouldUpdatePreviewElement,
            onBeforeElChildrenUpdated: (l, n) => math.updateChildren(l, n) && shouldUpdatePreviewChildren(l, n),
            onElUpdated: (el) => collectPendingMermaidWrapper(el, pendingWrappers),
            onNodeAdded: (added) => { math.added(added); collectPendingMermaidWrapper(added, pendingWrappers); },
          });
          insertedElements.push(live as Element);
        } else {
          live.replaceWith(node);
          if (node.nodeType === Node.ELEMENT_NODE) {
            insertedElements.push(node as Element);
            walkSubtree(node as Element, (el) => { math.added(el); collectPendingMermaidWrapper(el, pendingWrappers); });
          }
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
    if (coordinator && pendingWrappers.size > 0) {
      mermaidPatch = renderPendingMermaidBlocks(root, pendingWrappers, descriptors, coordinator);
    }
  }

  const oldStartLine = previous[prefix]?.startLine ?? Number.POSITIVE_INFINITY;
  const oldStopLine = previous[oldEnd]?.startLine ?? Number.POSITIVE_INFINITY;
  const suffixHasMath = mathDelta !== 0 || previous[previous.length - 1]!.mathOffset > (previous[oldEnd]?.mathOffset ?? 0) ||
    (previous[previous.length - 1]!.source.mathCount > 0);
  if (stop && (suffixDelta !== 0 || mathDelta !== 0)) {
    if (!(mathDelta === 0 && shiftCachedSuffix?.(oldStopLine, suffixDelta, suffixHasMath))) {
      shiftSuffixAttributes(stop, suffixDelta, mathDelta, suffixHasMath);
    }
  }
  reconcileCheckboxes(root);
  return { patched: true, mermaidPatch, changedNodes, oldStartLine, oldStopLine, insertedElements, suffixDelta };
}

export function patchPreviewRoot(
  liveRoot: HTMLElement, nextRoot: HTMLElement, coord: MermaidRenderCoordinator, slots?: PreviewMathSlots,
): Promise<void> {
  const math = new MathDOMPatch(nextRoot, slots);
  const descriptors = prepareMermaidBlocks(nextRoot, coord);
  const pendingWrappers = new Set<HTMLElement>();
  morphdom(liveRoot, nextRoot, {
    childrenOnly: true,
    onBeforeElUpdated: shouldUpdatePreviewElement,
    onBeforeElChildrenUpdated: (l, n) => math.updateChildren(l, n) && shouldUpdatePreviewChildren(l, n),
    onElUpdated: (el) => collectPendingMermaidWrapper(el, pendingWrappers),
    onNodeAdded: (node) => { math.added(node); collectPendingMermaidWrapper(node, pendingWrappers); },
  });
  math.finish();
  return renderPendingMermaidBlocks(liveRoot, pendingWrappers, descriptors, coord);
}

const matchesSegment = (a: MarkdownDOMSegment, b: MarkdownDOMSegment): boolean =>
  a.source === b.source && a.headingIDs.length === b.headingIDs.length &&
  a.headingIDs.every((id, i) => id === b.headingIDs[i]) && (a.firstNode === 0) === (b.firstNode === 0);

function shiftSuffixAttributes(start: ChildNode, lineDelta: number, mathDelta: number, hasMath: boolean): void {
  const stack: Element[] = [];
  for (let node: ChildNode | null = start; node; node = node.nextSibling) {
    if (node.nodeType === Node.ELEMENT_NODE) stack.push(node as Element);
  }
  while (stack.length > 0) {
    const el = stack.pop()!;
    if (lineDelta !== 0) {
      const line = el.getAttribute("data-line");
      if (line !== null) el.setAttribute("data-line", String(Number(line) + lineDelta));
      if (hasMath && el.tagName === "DIV") {
        const end = el.getAttribute("data-line-end");
        if (end !== null) el.setAttribute("data-line-end", String(Number(end) + lineDelta));
      }
    }
    if (mathDelta !== 0) {
      const idx = el.getAttribute("data-math-index");
      if (idx !== null) el.setAttribute("data-math-index", String(Number(idx) + mathDelta));
    }
    const tag = el.tagName;
    if (tag === "PRE" || tag === "HR") continue;
    if ((tag === "DIV" || tag === "SPAN") && (el.classList.contains("katex") || el.classList.contains("mermaid-rendered"))) continue;
    if (containerTags.has(tag) || (hasMath && (tag === "P" || tag.startsWith("H")))) {
      for (let c = el.firstElementChild; c; c = c.nextElementSibling) stack.push(c);
    }
  }
}

function reconcileCheckboxes(root: HTMLElement): void {
  const inputs = root.getElementsByTagName("input");
  for (let i = 0; i < inputs.length; i += 1) {
    const input = inputs[i]!;
    if (input.checked !== input.defaultChecked) input.checked = input.defaultChecked;
  }
}

function walkSubtree(root: Element, fn: (el: Element) => void): void {
  fn(root);
  for (let c = root.firstElementChild; c; c = c.nextElementSibling) walkSubtree(c, fn);
}
