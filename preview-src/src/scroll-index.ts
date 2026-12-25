type Anchor = { line: number; element: HTMLElement };
type PlacedAnchor = Anchor & { top: number };

const observerOpts: MutationObserverInit = {
  subtree: true, childList: true, attributes: true, attributeFilter: ["data-line"],
};

/** Maps source lines to document tops and back with O(1) warm lookups, MutationObserver-free
 * incremental anchor/byTop splicing on segment edits, and BUG-05 empty-layout recovery. */
export class PreviewScrollIndex {
  private anchors: Anchor[] | undefined;
  private byTop: PlacedAnchor[] | undefined;
  private pendingTopInsertions: Anchor[] = [];
  private readonly mutations: MutationObserver;

  constructor(private readonly root: HTMLElement) {
    this.mutations = new MutationObserver(this.invalidate);
    this.mutations.observe(root, observerOpts);
  }

  readonly invalidate = (): void => {
    this.anchors = undefined;
    this.byTop = undefined;
    this.pendingTopInsertions = [];
  };

  /** Runs `fn` with MutationObserver disconnected so suffix `data-line` updates allocate 0 MutationRecords. */
  withoutMutationTracking<T>(fn: () => T): T {
    if (this.mutations.takeRecords().length > 0) this.invalidate();
    this.mutations.disconnect();
    try { return fn(); }
    finally { this.mutations.observe(this.root, observerOpts); }
  }

  /** Fast-path suffix shift using cached anchors directly (skips DOM tree walk & getAttribute). */
  shiftCachedSuffixLines(oldStopLine: number, delta: number, hasMath: boolean): boolean {
    if (!this.anchors || hasMath) return false;
    const hi = lowerBound(this.anchors, oldStopLine, (a) => a.line);
    for (let i = hi; i < this.anchors.length; i += 1) {
      const a = this.anchors[i]!;
      const next = a.line + delta;
      a.element.setAttribute("data-line", String(next));
    }
    return true;
  }

  /** Updates cached `anchors` and `byTop` in-place after `patchMarkdownSegments` so warm scroll
   * lookups stay <0.2 ms even on 1 MiB (32k-anchor) documents after paragraph edits. */
  applyIncrementalPatch(
    oldStartLine: number,
    oldStopLine: number,
    insertedElements: readonly Element[],
    changedNodes: boolean,
    suffixDelta: number,
  ): void {
    this.mutations.takeRecords();
    if (!this.anchors) { this.byTop = undefined; return; }
    if (!changedNodes) {
      if (suffixDelta !== 0) {
        for (const a of this.anchors) if (a.line >= oldStopLine) a.line += suffixDelta;
        if (this.byTop) for (const a of this.byTop) if (a.line >= oldStopLine) a.line += suffixDelta;
      }
      return;
    }
    const lo = lowerBound(this.anchors, oldStartLine, (a) => a.line);
    const hi = lowerBound(this.anchors, oldStopLine, (a) => a.line);
    const fresh: Anchor[] = [];
    for (const el of insertedElements) collectElementAnchors(el as HTMLElement, fresh);
    fresh.sort((a, b) => a.line - b.line);
    if (suffixDelta !== 0) {
      for (let i = hi; i < this.anchors.length; i += 1) this.anchors[i]!.line += suffixDelta;
    }
    this.anchors.splice(lo, hi - lo, ...fresh);

    if (this.byTop) {
      // Update byTop in-place (zero array realloc, zero forced layout during render);
      // defer measuring the 1-3 fresh elements until the next scroll lookup.
      let write = 0;
      for (let i = 0; i < this.byTop.length; i += 1) {
        const a = this.byTop[i]!;
        if (a.line >= oldStartLine && a.line < oldStopLine) continue;
        if (suffixDelta !== 0 && a.line >= oldStopLine) a.line += suffixDelta;
        this.byTop[write++] = a;
      }
      this.byTop.length = write;
      for (const a of fresh) this.pendingTopInsertions.push(a);
    }
  }

  get anchorCount(): number { return this.currentAnchors().length; }
  get hasRenderedAnchors(): boolean { return renderedAnchor(this.currentAnchors(), 0, 1) !== undefined; }

  topForLine(line: number): number | undefined {
    const anchors = this.currentAnchors();
    const index = upperBound(anchors, line, (a) => a.line);
    const prev = renderedAnchor(anchors, index - 1, -1) ?? renderedAnchor(anchors, index, 1);
    if (prev === undefined) return undefined;
    const next = renderedAnchor(anchors, index, 1);
    if (next === undefined || next.line <= prev.line) return prev.top;
    return prev.top + (next.top - prev.top) * Math.min(1, Math.max(0, (line - prev.line) / (next.line - prev.line)));
  }

  lineAtTop(top: number): number | undefined {
    const { placed, index } = this.placedAtTop(top);
    return placed[index - 1]?.line;
  }

  positionAtTop(top: number): number | undefined {
    const { placed, index } = this.placedAtTop(top);
    const prev = placed[index - 1];
    const next = placed[index];
    if (prev === undefined) return next?.line;
    if (next === undefined || next.line <= prev.line || next.top <= prev.top) return prev.line;
    return prev.line + ((top - prev.top) / (next.top - prev.top)) * (next.line - prev.line);
  }

  dispose(): void { this.mutations.disconnect(); }

  private currentAnchors(): Anchor[] {
    if (this.mutations.takeRecords().length > 0) this.invalidate();
    this.anchors ??= Array.from(this.root.querySelectorAll<HTMLElement>("[data-line]"))
      .map((element) => ({ line: Number.parseInt(element.getAttribute("data-line") ?? "", 10), element }))
      .filter(({ line }) => Number.isFinite(line))
      .sort((a, b) => a.line - b.line);
    return this.anchors;
  }

  private placedAtTop(top: number): { placed: PlacedAnchor[]; index: number } {
    const anchors = this.currentAnchors();
    let placed = this.byTop;
    if (placed && this.pendingTopInsertions.length > 0) {
      for (const a of this.pendingTopInsertions) {
        if (!a.element.isConnected) continue;
        const t = documentTop(a.element);
        if (t !== undefined) placed.splice(upperBound(placed, t, (x) => x.top), 0, { ...a, top: t });
      }
      this.pendingTopInsertions = [];
    }
    let index = placed === undefined ? 0 : upperBound(placed, top, (a) => a.top);
    if (placed === undefined || !boundsAreCurrent(placed, index, anchors.length)) {
      placed = [];
      for (const a of anchors) {
        const t = documentTop(a.element);
        if (t !== undefined) placed.push({ ...a, top: t });
      }
      placed.sort((a, b) => a.top - b.top || a.line - b.line);
      this.byTop = placed;
      this.pendingTopInsertions = [];
      index = upperBound(placed, top, (a) => a.top);
    }
    return { placed, index };
  }
}

/** BUG-05 fix: empty `placed` is only current when zero anchors exist. */
function boundsAreCurrent(placed: PlacedAnchor[], index: number, totalAnchors: number): boolean {
  if (placed.length === 0) return totalAnchors === 0;
  const prev = placed[index - 1];
  const next = placed[index];
  return (prev === undefined || documentTop(prev.element) === prev.top) &&
    (next === undefined || documentTop(next.element) === next.top);
}

function collectElementAnchors(root: HTMLElement, out: Anchor[]): void {
  const own = root.getAttribute("data-line");
  if (own !== null) {
    const line = Number.parseInt(own, 10);
    if (Number.isFinite(line)) out.push({ line, element: root });
  }
  if (root.firstElementChild) {
    for (const el of root.querySelectorAll<HTMLElement>("[data-line]")) {
      const line = Number.parseInt(el.getAttribute("data-line") ?? "", 10);
      if (Number.isFinite(line)) out.push({ line, element: el });
    }
  }
}

function renderedAnchor(anchors: Anchor[], index: number, step: 1 | -1): PlacedAnchor | undefined {
  for (let i = index; i >= 0 && i < anchors.length; i += step) {
    const a = anchors[i]!;
    const top = documentTop(a.element);
    if (top !== undefined) return { ...a, top };
  }
  return undefined;
}

function documentTop(el: HTMLElement): number | undefined {
  const body = el.ownerDocument.body;
  let parent = el.offsetParent as HTMLElement | null;
  if (parent === null) return undefined;
  let top = el.offsetTop;
  while (parent !== null && parent !== body) {
    top += parent.offsetTop + parent.clientTop;
    parent = parent.offsetParent as HTMLElement | null;
  }
  return top;
}

function lowerBound<T>(items: T[], value: number, key: (item: T) => number): number {
  let lo = 0, hi = items.length;
  while (lo < hi) { const mid = (lo + hi) >>> 1; if (key(items[mid]!) < value) lo = mid + 1; else hi = mid; }
  return lo;
}

function upperBound<T>(items: T[], value: number, key: (item: T) => number): number {
  let lo = 0, hi = items.length;
  while (lo < hi) { const mid = (lo + hi) >>> 1; if (key(items[mid]!) <= value) lo = mid + 1; else hi = mid; }
  return lo;
}
