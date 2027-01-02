type Anchor = { line: number; element: HTMLElement };
type PlacedAnchor = Anchor & { top: number };

const observerOpts: MutationObserverInit = {
  subtree: true,
  childList: true,
  attributes: true,
  attributeFilter: ["data-line"],
};

/** Maps source lines to document tops and back with O(1) warm lookups, MutationObserver-free
 * incremental anchor/byTop splicing on segment edits, and BUG-05 empty-layout recovery. */
export class PreviewScrollIndex {
  private anchors?: Anchor[];
  private byTop?: PlacedAnchor[];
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
  get anchorCount(): number {
    return this.currentAnchors().length;
  }
  /** Whether any laid-out element maps back to a source line. */
  get hasRenderedAnchors(): boolean {
    return renderedAnchor(this.currentAnchors(), 0, 1) !== undefined;
  }
  /** The source line of the last anchor starting at or above `top`. */
  lineAtTop(top: number): number | undefined {
    const { placed, index } = this.placedAtTop(top);
    return placed[index - 1]?.line;
  }
  dispose(): void {
    this.mutations.disconnect();
  }

  withoutMutationTracking<T>(fn: () => T): T {
    if (this.mutations.takeRecords().length > 0) this.invalidate();
    this.mutations.disconnect();
    try {
      return fn();
    } finally {
      this.mutations.observe(this.root, observerOpts);
    }
  }

  shiftCachedSuffixLines(oldStopLine: number, delta: number, hasMath: boolean): boolean {
    if (!this.anchors || hasMath) return false;
    for (let i = bisect(this.anchors, oldStopLine, (a) => a.line, false); i < this.anchors.length; i += 1) {
      const a = this.anchors[i]!;
      a.element.setAttribute("data-line", String(a.line + delta));
    }
    return true;
  }

  applyIncrementalPatch(
    oldStartLine: number,
    oldStopLine: number,
    insertedElements: readonly Element[],
    changedNodes: boolean,
    suffixDelta: number,
  ): void {
    this.mutations.takeRecords();
    if (!this.anchors) {
      this.byTop = undefined;
      return;
    }
    if (!changedNodes) {
      if (suffixDelta !== 0) {
        for (const a of this.anchors) if (a.line >= oldStopLine) a.line += suffixDelta;
        if (this.byTop) for (const a of this.byTop) if (a.line >= oldStopLine) a.line += suffixDelta;
      }
      return;
    }
    const lo = bisect(this.anchors, oldStartLine, (a) => a.line, false),
      hi = bisect(this.anchors, oldStopLine, (a) => a.line, false);
    const fresh: Anchor[] = [];
    for (const el of insertedElements) collectElementAnchors(el as HTMLElement, fresh);
    fresh.sort((a, b) => a.line - b.line);
    // Anchors of an earlier edit that still wait for a top are replaced like the others.
    const replaced = new Set(this.anchors.slice(lo, hi));
    if (suffixDelta !== 0)
      for (let i = hi; i < this.anchors.length; i += 1) this.anchors[i]!.line += suffixDelta;
    this.anchors = this.anchors.slice(0, lo).concat(fresh, this.anchors.slice(hi));
    if (this.byTop) {
      let write = 0;
      for (let i = 0; i < this.byTop.length; i += 1) {
        const a = this.byTop[i]!;
        if (a.line >= oldStartLine && a.line < oldStopLine) continue;
        if (suffixDelta !== 0 && a.line >= oldStopLine) a.line += suffixDelta;
        this.byTop[write++] = a;
      }
      this.byTop.length = write;
      this.pendingTopInsertions = this.pendingTopInsertions.filter((a) => !replaced.has(a)).concat(fresh);
    }
  }

  /** Document top for a (possibly fractional) source line, interpolated between the
   * nearest rendered anchors. */
  topForLine(line: number): number | undefined {
    const anchors = this.currentAnchors(),
      index = bisect(anchors, line, (a) => a.line, true);
    const prev = renderedAnchor(anchors, index - 1, -1) ?? renderedAnchor(anchors, index, 1);
    if (prev === undefined) return undefined;
    const next = renderedAnchor(anchors, index, 1);
    if (next === undefined || next.line <= prev.line) return prev.top;
    return (
      prev.top +
      (next.top - prev.top) * Math.min(1, Math.max(0, (line - prev.line) / (next.line - prev.line)))
    );
  }

  /** Fractional source position at `top`, the inverse of `topForLine` between two
   * anchors in source order. Used to keep the same content in view across reflow. */
  positionAtTop(top: number): number | undefined {
    const { placed, index } = this.placedAtTop(top),
      prev = placed[index - 1],
      next = placed[index];
    if (prev === undefined) return next?.line;
    if (next === undefined || next.line <= prev.line || next.top <= prev.top) return prev.line;
    return prev.line + ((top - prev.top) / (next.top - prev.top)) * (next.line - prev.line);
  }

  private currentAnchors(): Anchor[] {
    if (this.mutations.takeRecords().length > 0) this.invalidate();
    if (!this.anchors) {
      const anchors: Anchor[] = [];
      for (const el of this.root.querySelectorAll<HTMLElement>("[data-line]")) pushAnchor(el, anchors);
      anchors.sort((a, b) => a.line - b.line);
      this.anchors = anchors;
    }
    return this.anchors;
  }

  private placedAtTop(top: number): { placed: PlacedAnchor[]; index: number } {
    const anchors = this.currentAnchors();
    let placed = this.byTop;
    if (placed && this.pendingTopInsertions.length > 0) {
      for (const a of this.pendingTopInsertions) {
        const t = a.element.isConnected ? documentTop(a.element) : undefined;
        if (t !== undefined)
          placed.splice(
            bisect(placed, t, (x) => x.top, true),
            0,
            { ...a, top: t },
          );
      }
      this.pendingTopInsertions = [];
    }
    let index = placed === undefined ? 0 : bisect(placed, top, (a) => a.top, true);
    if (placed === undefined || !boundsAreCurrent(placed, index, anchors)) {
      placed = [];
      for (const a of anchors) {
        const t = documentTop(a.element);
        if (t !== undefined) placed.push({ ...a, top: t });
      }
      placed.sort((a, b) => a.top - b.top || a.line - b.line);
      this.byTop = placed;
      this.pendingTopInsertions = [];
      index = bisect(placed, top, (a) => a.top, true);
    }
    return { placed, index };
  }
}

/** BUG-05 fix: empty `placed` is only current when zero anchors exist. */
function boundsAreCurrent(placed: PlacedAnchor[], index: number, anchors: Anchor[]): boolean {
  if (placed.length === 0) return anchors.length === 0;
  const prev = placed[index - 1],
    next = placed[index];
  if (
    (prev !== undefined && documentTop(prev.element) !== prev.top) ||
    (next !== undefined && documentTop(next.element) !== next.top)
  )
    return false;
  if (prev === undefined) return true;
  // An anchor that an edit moved keeps its old place in the list, so the one that comes after `prev`
  // in the source can belong here and be missing.
  const following = bisect(anchors, prev.line, (a) => a.line, true);
  if (anchors[following]?.element === next?.element) return true;
  const top = renderedAnchor(anchors, following, 1)?.top;
  return top === undefined || top <= prev.top || (next !== undefined && top >= next.top);
}

function pushAnchor(el: HTMLElement, out: Anchor[]): void {
  const raw = el.getAttribute("data-line"),
    line = raw === null ? Number.NaN : Number.parseInt(raw, 10);
  if (Number.isFinite(line)) out.push({ line, element: el });
}

function collectElementAnchors(root: HTMLElement, out: Anchor[]): void {
  pushAnchor(root, out);
  if (root.firstElementChild)
    for (const el of root.querySelectorAll<HTMLElement>("[data-line]")) pushAnchor(el, out);
}

/** The nearest anchor from `index` in `step` direction that is laid out, with its top. */
function renderedAnchor(anchors: Anchor[], index: number, step: 1 | -1): PlacedAnchor | undefined {
  for (let i = index; i >= 0 && i < anchors.length; i += step) {
    const a = anchors[i]!,
      top = documentTop(a.element);
    if (top !== undefined) return { ...a, top };
  }
  return undefined;
}

/** Layout-space top, independent of the scroll position. `offsetTop` is relative to the
 * offset parent, so walk positioned ancestors and table cells (tables/MDX). Unrendered
 * elements (`display: none`, closed `<details>`, detached) have no offset parent. */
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

function bisect<T>(items: T[], value: number, key: (item: T) => number, upper: boolean): number {
  let lo = 0,
    hi = items.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1,
      k = key(items[mid]!);
    if (upper ? k <= value : k < value) lo = mid + 1;
    else hi = mid;
  }
  return lo;
}
