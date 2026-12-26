import morphdom from "morphdom";
import { shouldUpdatePreviewElement } from "./mermaid-renderer";
import { type MarkdownDOMSegment, markdownRangeHTML } from "./segmented-render";
import { keepsPageOnlyNode, pageOnlyAttribute, previewNodeKey, textEditGuard } from "./text-edit-guard";

export function patchMarkdownSegments(
  root: HTMLElement,
  previous: MarkdownDOMSegment[],
  segments: MarkdownDOMSegment[],
  parse: (html: string) => HTMLElement,
): boolean {
  if (!previous.length || !segments.length) return false;
  const nodeCount = previous[previous.length - 1].endNode;
  if (nodeCount !== root.childNodes.length) return false;
  // A block the editing session put in the page only is no segment's node.
  if (textEditGuard.active && root.querySelector(`:scope > [${pageOnlyAttribute}]`)) return false;

  const limit = Math.min(previous.length, segments.length);
  let prefix = 0;
  while (prefix < limit && previous[prefix].startLine === segments[prefix].startLine &&
    matches(previous[prefix], segments[prefix])) prefix++;
  let oldEnd = previous.length;
  let newEnd = segments.length;
  const suffixDelta = segments[newEnd - 1].startLine - previous[oldEnd - 1].startLine;
  while (oldEnd > prefix && newEnd > prefix &&
    segments[newEnd - 1].startLine - previous[oldEnd - 1].startLine === suffixDelta &&
    matches(previous[oldEnd - 1], segments[newEnd - 1])) {
    oldEnd--;
    newEnd--;
  }
  if (prefix === 0 && oldEnd === previous.length) return false;

  const stop = root.childNodes[previous[oldEnd]?.firstNode ?? nodeCount] ?? null;
  let live: ChildNode | null = root.childNodes[previous[prefix]?.firstNode ?? nodeCount] ?? null;
  if (prefix !== oldEnd || prefix !== newEnd) {
    const incoming = parse(markdownRangeHTML(segments, prefix, newEnd));
    for (const node of Array.from(incoming.childNodes)) {
      if (live === stop || live === null) {
        root.insertBefore(node, stop);
      } else {
        const sibling: ChildNode | null = live.nextSibling;
        if (live.nodeName === node.nodeName) {
          morphdom(live, node, {
            getNodeKey: previewNodeKey,
            onBeforeElUpdated: shouldUpdatePreviewElement,
            onBeforeNodeDiscarded: keepsPageOnlyNode,
          });
        } else {
          live.replaceWith(node);
        }
        live = sibling;
      }
    }
    while (live && live !== stop) {
      const sibling: ChildNode | null = live.nextSibling;
      live.remove();
      live = sibling;
    }
  }

  if (stop && suffixDelta) shiftSourceLines(stop, suffixDelta);
  for (const input of root.querySelectorAll<HTMLInputElement>("input:checked:not([checked]), input[checked]:not(:checked)")) {
    input.checked = input.defaultChecked;
  }
  return true;
}

function matches(previous: MarkdownDOMSegment, next: MarkdownDOMSegment): boolean {
  return previous.source === next.source && previous.headingIDs.every((id, index) => id === next.headingIDs[index]) &&
    (previous.firstNode === 0) === (next.firstNode === 0);
}

function shiftSourceLines(start: ChildNode, delta: number): void {
  const active = textEditGuard.active;
  for (let node: ChildNode | null = start; node; node = node.nextSibling) {
    if (!(node instanceof HTMLElement)) continue;
    if (node.hasAttribute("data-line")) shiftLine(node, delta);
    shiftDescendants(node, delta);
    if (active?.composition && node.contains(active.block)) shiftDescendants(active.composition.snapshot, delta);
  }
}

function shiftDescendants(block: HTMLElement, delta: number): void {
  for (const element of block.querySelectorAll<HTMLElement>("[data-line]")) shiftLine(element, delta);
}

function shiftLine(element: HTMLElement, delta: number): void {
  element.dataset.line = String(Number(element.dataset.line) + delta);
}
