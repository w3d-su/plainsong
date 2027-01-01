import { languageClass } from "./code-highlight";
import type {
  MermaidBlockDescriptor,
  MermaidBlockOutcome,
  MermaidRenderCoordinator,
  PreparedMermaidBlocks,
} from "./mermaid";
import { sanitizeMermaidSVGString } from "./mermaid-sanitize";

const matchesDescriptor = (el: HTMLElement, d: MermaidBlockDescriptor): boolean =>
  el.dataset.mermaidSource === d.source &&
  el.dataset.mermaidOrdinal === String(d.ordinal) &&
  el.dataset.mermaidGeneration === String(d.themeGeneration);

export function markMermaidWrapperPending(wrapper: HTMLElement, d: MermaidBlockDescriptor): void {
  wrapper.classList.add("mermaid-rendered", "mermaid-pending");
  wrapper.dataset.mermaidSource = d.source;
  wrapper.dataset.mermaidOrdinal = String(d.ordinal);
  wrapper.dataset.mermaidGeneration = String(d.themeGeneration);
}

export function prepareMermaidBlocks(
  root: ParentNode,
  coord: MermaidRenderCoordinator,
  startOrdinal = 0,
): PreparedMermaidBlocks {
  const descriptors: Array<MermaidBlockDescriptor | undefined> = [];
  const blocks = Array.from(
    root.querySelectorAll<HTMLElement>("pre > code.language-mermaid, pre > code.lang-mermaid"),
  );
  for (let i = 0; i < blocks.length; i += 1) {
    const code = blocks[i]!,
      pre = code.closest("pre");
    if (!pre) continue;
    const ordinal = startOrdinal + i,
      d = coord.descriptor(code.textContent ?? "", ordinal),
      wrapper = (pre.ownerDocument ?? document).createElement("div");
    if (pre.dataset.line !== undefined) wrapper.dataset.line = pre.dataset.line; // BUG-06
    markMermaidWrapperPending(wrapper, d);
    pre.replaceWith(wrapper);
    descriptors[ordinal] = d;
  }
  return descriptors;
}

export function collectPendingMermaidWrapper(node: Node, pending: Set<HTMLElement>): void {
  if (
    node instanceof HTMLElement &&
    node.classList.contains("mermaid-rendered") &&
    node.classList.contains("mermaid-pending")
  )
    pending.add(node);
}

export function applyMermaidBlockOutcome(
  wrapper: HTMLElement,
  d: MermaidBlockDescriptor,
  outcome: MermaidBlockOutcome,
  alreadySanitized = false,
): boolean {
  if (
    outcome.kind === "stale" ||
    !wrapper.classList.contains("mermaid-pending") ||
    !matchesDescriptor(wrapper, d)
  )
    return false;
  wrapper.classList.remove("mermaid-pending", "mermaid-error");
  if (outcome.kind === "success") {
    const tpl = (wrapper.ownerDocument ?? document).createElement("template");
    tpl.innerHTML = alreadySanitized ? outcome.svg : sanitizeMermaidSVGString(outcome.svg);
    wrapper.replaceChildren(tpl.content);
  } else {
    wrapper.classList.add("mermaid-error");
    wrapper.textContent = outcome.message;
  }
  return true;
}

export async function renderPendingMermaidBlocks(
  liveRoot: HTMLElement,
  pendingWrappers: ReadonlySet<HTMLElement>,
  descriptors: PreparedMermaidBlocks,
  coord: MermaidRenderCoordinator,
): Promise<void> {
  const misses: Array<{ d: MermaidBlockDescriptor; wrapper: HTMLElement }> = [];
  for (const wrapper of pendingWrappers) {
    const ordinal = Number.parseInt(wrapper.dataset.mermaidOrdinal ?? "", 10),
      d = descriptors[ordinal];
    if (!Number.isSafeInteger(ordinal) || !d || !matchesDescriptor(wrapper, d)) continue;
    const cached = coord.cachedOutcome(d);
    if (cached) {
      if (liveRoot.contains(wrapper)) applyMermaidBlockOutcome(wrapper, d, cached, true);
    } else misses.push({ d, wrapper });
  }
  misses.sort((a, b) => a.d.ordinal - b.d.ordinal);
  for (const { d, wrapper } of misses) {
    // The next document may have removed this wrapper or reused it for its own diagram.
    if (!liveRoot.contains(wrapper) || !matchesDescriptor(wrapper, d)) continue;
    const outcome = await coord.render(d);
    if (liveRoot.contains(wrapper)) applyMermaidBlockOutcome(wrapper, d, outcome, true);
  }
}

export async function rerenderVisibleMermaidBlocks(
  liveRoot: HTMLElement,
  coord: MermaidRenderCoordinator,
): Promise<void> {
  const descriptors: Array<MermaidBlockDescriptor | undefined> = [],
    pending = new Set<HTMLElement>();
  for (const wrapper of liveRoot.querySelectorAll<HTMLElement>(".mermaid-rendered")) {
    const source = wrapper.dataset.mermaidSource,
      ordinal = Number.parseInt(wrapper.dataset.mermaidOrdinal ?? "", 10);
    if (source === undefined || !Number.isSafeInteger(ordinal)) continue;
    const d = coord.descriptor(source, ordinal);
    markMermaidWrapperPending(wrapper, d);
    descriptors[ordinal] = d;
    pending.add(wrapper);
  }
  await renderPendingMermaidBlocks(liveRoot, pending, descriptors, coord);
}

export function shouldUpdatePreviewElement(fromEl: Element, toEl: Element): boolean {
  if (!(fromEl instanceof HTMLElement) || !(toEl instanceof HTMLElement)) return true;
  if (
    fromEl.classList.contains("mermaid-rendered") &&
    !fromEl.classList.contains("mermaid-error") &&
    !fromEl.classList.contains("mermaid-pending") &&
    toEl.classList.contains("mermaid-rendered") &&
    toEl.classList.contains("mermaid-pending") &&
    fromEl.dataset.mermaidSource !== undefined &&
    fromEl.dataset.mermaidSource === toEl.dataset.mermaidSource &&
    fromEl.dataset.mermaidOrdinal === toEl.dataset.mermaidOrdinal &&
    fromEl.dataset.mermaidGeneration === toEl.dataset.mermaidGeneration
  ) {
    if (toEl.dataset.line !== fromEl.dataset.line) {
      if (toEl.dataset.line === undefined) delete fromEl.dataset.line;
      else fromEl.dataset.line = toEl.dataset.line;
    }
    return false;
  }
  return (
    !fromEl.matches("pre code") ||
    !toEl.matches("pre code") ||
    fromEl.textContent !== toEl.textContent ||
    (fromEl.dataset.plainsongLanguage ?? languageClass(fromEl)) !== languageClass(toEl)
  );
}

export function shouldUpdatePreviewChildren(fromEl: Element, toEl: Element): boolean {
  if (
    !(fromEl instanceof HTMLElement) ||
    !(toEl instanceof HTMLElement) ||
    !toEl.classList.contains("mermaid-rendered") ||
    !toEl.classList.contains("mermaid-pending")
  )
    return true;
  const svg = fromEl.firstElementChild;
  return !(svg?.localName === "svg" && svg.namespaceURI === "http://www.w3.org/2000/svg");
}
