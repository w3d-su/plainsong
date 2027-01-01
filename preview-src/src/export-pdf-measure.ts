import { flushCodeHighlights } from "./code-highlight";

const atomicSelector =
  "img, svg, video, canvas, iframe, input, hr, tr, .katex, .katex-display, .plainsong-math-block, .mermaid-rendered";

/** Typed PDF DOM measurement called from Swift `ExportPDFCapture` (BUG-12: no offenders inside atomic subtrees). */
export function measureExportPDFSpans(doc: Document = document): string {
  const root = doc.getElementById("preview-root");
  if (!root)
    return JSON.stringify({
      spans: [],
      offenders: [],
      wide: [],
      baselineWidth: 0,
      paintedBottom: 0,
      bottomInset: 0,
    });
  flushCodeHighlights(root);
  const rootRect = root.getBoundingClientRect(),
    rootStyle = getComputedStyle(root);
  const padR = Number.parseFloat(rootStyle.paddingRight) || 0;
  const bottomInset =
    (Number.parseFloat(rootStyle.paddingBottom) || 0) + (Number.parseFloat(rootStyle.borderBottomWidth) || 0);
  const baselineWidth = Math.ceil(rootRect.right + window.scrollX),
    contentRight = rootRect.right + window.scrollX - padR;

  const atomics = new Set<Element>(root.querySelectorAll(atomicSelector));
  const insideAtomic = (node: Node): boolean => {
    for (
      let el = node.nodeType === Node.ELEMENT_NODE ? (node as Element) : node.parentElement;
      el && el !== root;
      el = el.parentElement
    )
      if (atomics.has(el)) return true;
    return false;
  };
  const spans: number[] = [],
    wide: number[] = [],
    clipCache = new Map<Element, number>();
  const clipRightFor = (el: Element): number => {
    const cached = clipCache.get(el);
    if (cached !== undefined) return cached;
    let limit = el === root ? Number.POSITIVE_INFINITY : clipRightFor(el.parentElement || root);
    if (getComputedStyle(el).overflowX !== "visible") {
      const box = el.getBoundingClientRect();
      limit = Math.min(limit, box.left + el.clientLeft + el.clientWidth + window.scrollX);
    }
    clipCache.set(el, limit);
    return limit;
  };
  const pushWide = (rect: DOMRect, clipRight: number): void => {
    if (rect.height <= 0) return;
    const right = Math.min(rect.right + window.scrollX, clipRight);
    if (right > contentRight + 0.5)
      wide.push(rect.top + window.scrollY, rect.bottom + window.scrollY, right + padR);
  };
  const pushRect = (rect: DOMRect, clipRight: number): void => {
    if (rect.height <= 0) return;
    const top = rect.top + window.scrollY,
      bottom = rect.bottom + window.scrollY;
    if (top !== spans[spans.length - 2] || bottom !== spans[spans.length - 1]) spans.push(top, bottom);
    pushWide(rect, clipRight);
  };

  let paintedBottom = 0;
  for (const el of atomics) {
    const rect = el.getBoundingClientRect();
    paintedBottom = Math.max(paintedBottom, rect.bottom + window.scrollY);
    pushRect(rect, clipRightFor(el.parentElement || root));
  }
  const walker = doc.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
    acceptNode: (n) =>
      !n.textContent?.trim() || insideAtomic(n) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT,
  });
  const range = doc.createRange();
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    range.selectNodeContents(node);
    const clipRight = clipRightFor(node.parentElement || root);
    for (const rect of range.getClientRects()) pushRect(rect, clipRight);
  }
  const offenders: Array<{ tag: string; className: string; minY: number; maxY: number }> = [],
    stack: Array<{ el: Element; inAtomic: boolean }> = Array.from(root.children, (el) => ({
      el,
      inAtomic: false,
    }));
  while (stack.length > 0) {
    const { el, inAtomic } = stack.pop()!;
    if (el.matches(".katex-mathml")) continue; // For assistive technology, never painted.
    const rect = el.getBoundingClientRect(),
      parent = el.parentElement || root;
    for (let c = el.firstElementChild; c; c = c.nextElementSibling)
      stack.push({ el: c, inAtomic: inAtomic || atomics.has(el) });
    if (inAtomic) {
      // Math and diagrams can paint past their box. The line for today in a Gantt chart is not
      // content of its own: it can stand years away from the chart.
      if (!el.matches("svg .today") && rect.right + window.scrollX > contentRight)
        pushWide(rect, clipRightFor(parent));
      if (!el.closest("svg")) paintedBottom = Math.max(paintedBottom, rect.bottom + window.scrollY);
      continue;
    }
    const style = getComputedStyle(el);
    paintedBottom = Math.max(paintedBottom, rect.bottom + window.scrollY);
    pushWide(rect, clipRightFor(parent));
    if (
      style.position === "fixed" ||
      style.position === "sticky" ||
      (style.transform && style.transform !== "none") ||
      style.float === "left" ||
      style.float === "right"
    ) {
      offenders.push({
        tag: el.tagName.toLowerCase(),
        className: typeof el.className === "string" ? el.className : "",
        minY: rect.top + window.scrollY,
        maxY: rect.bottom + window.scrollY,
      });
    }
  }
  return JSON.stringify({ spans, offenders, wide, baselineWidth, paintedBottom, bottomInset });
}
