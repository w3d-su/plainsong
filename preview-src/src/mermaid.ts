import { languageClass } from "./code-highlight";
import { sanitizeCSSURLs, sanitizeStyleText } from "./css-sanitize";

export const MERMAID_RENDER_CACHE_CAPACITY = 64;
export const MERMAID_SCRIPT_SOURCE = "mermaid.js";
const CANONICAL_RENDER_ID = "plainsong-m-tpl";

export const MERMAID_SECURE_KEYS = [
  "secure", "securityLevel", "startOnLoad", "maxTextSize",
  "suppressErrorRendering", "maxEdges", "themeCSS",
] as const;

export interface MermaidInitialization {
  startOnLoad: false;
  securityLevel: "strict";
  suppressErrorRendering: true;
  secure: readonly string[];
  theme: "dark" | "default";
}
export interface MermaidRenderResult { svg: string }
export interface MermaidAPI {
  initialize(configuration: MermaidInitialization): void;
  render(id: string, source: string): Promise<MermaidRenderResult>;
}
export interface MermaidBlockDescriptor { source: string; ordinal: number; themeGeneration: number }
export type MermaidBlockOutcome =
  | { kind: "success"; svg: string; fromCache: boolean }
  | { kind: "error"; message: string }
  | { kind: "stale" };

declare global { interface Window { PlainsongMermaid?: { default: MermaidAPI } } }

export class LazyMermaid {
  private api: MermaidAPI | undefined;
  private loading: Promise<MermaidAPI> | undefined;
  private config: MermaidInitialization | undefined;
  constructor(private readonly load: () => Promise<MermaidAPI>) {}
  get isLoaded(): boolean { return this.api !== undefined; }

  readonly initialize = (config: MermaidInitialization): void => {
    this.config = config;
    this.api?.initialize(config);
  };

  readonly render = async (id: string, source: string): Promise<MermaidRenderResult> => {
    if (!this.api) {
      this.loading ??= this.load().then(
        (api) => { if (this.config) api.initialize(this.config); this.api = api; return api; },
        (err: unknown) => { this.loading = undefined; throw err; },
      );
      await this.loading;
    }
    return this.api!.render(id, source);
  };
}

export function loadMermaidScript(doc: Document, source = MERMAID_SCRIPT_SOURCE): Promise<MermaidAPI> {
  const existing = doc.defaultView?.PlainsongMermaid?.default;
  if (existing) return Promise.resolve(existing);
  return new Promise((resolve, reject) => {
    const script = doc.createElement("script");
    script.src = source;
    script.async = true;
    const fail = () => { script.remove(); reject(new Error("Mermaid failed to load")); };
    script.addEventListener("load", () => {
      const api = doc.defaultView?.PlainsongMermaid?.default;
      if (api) resolve(api); else fail();
    });
    script.addEventListener("error", fail);
    doc.head.append(script);
  });
}

// --- Hardened SVG Sanitizer (shares CSS Syntax L3 scanner with export-html) ---

const removedElements = [
  "script", "img", "image", "feImage", "picture", "source", "video", "audio", "track",
  "iframe", "frame", "frameset", "object", "embed", "applet", "form", "input", "button",
  "select", "textarea", "label", "link", "meta", "base",
  "animate", "animateColor", "set", "animateTransform", "animateMotion", "mpath", "discard", "font-face-uri",
].join(",");
const internalClasses = [
  "mermaid-rendered", "mermaid-pending", "mermaid-error", "mdx-error-banner", "preview-stale",
  "task-list-item", "contains-task-list", "export-image-placeholder",
];
const internalAttrs = new Set([
  "data-line", "data-line-end", "data-task-checkbox", "data-mermaid-source",
  "data-mermaid-ordinal", "data-mermaid-generation", "data-plainsong-original-src",
  "data-plainsong-blocked-src", "data-plainsong-language", "data-highlighted",
  "data-plainsong-math-slot", "ping", "background", "poster", "srcset", "xml:base",
  "action", "formaction", "manifest", "usemap", "archive", "codebase", "dynsrc", "lowsrc",
]);
const mermaidCSSOptions = { dropFontFace: true, blockedReplacement: "none", quoteFragments: false } as const;

export const sanitizedMermaidCSS = (css: string): string => sanitizeStyleText(css, undefined, mermaidCSSOptions);

export function sanitizeMermaidSVGString(svg: string): string {
  const inert = document.implementation.createHTMLDocument("");
  inert.body.innerHTML = svg;
  for (const el of inert.body.querySelectorAll(removedElements)) el.remove();
  const localIDs = new Set<string>();
  for (const el of inert.body.querySelectorAll("[id]")) if (el.id) localIDs.add(el.id);
  const useGraph = new Map<string, string>();
  for (const el of inert.body.querySelectorAll("*")) sanitizeElement(el, localIDs, useGraph);
  return inert.body.innerHTML;
}

export function sanitizedMermaidNodes(svg: string): Node[] {
  const inert = document.implementation.createHTMLDocument("");
  inert.body.innerHTML = sanitizeMermaidSVGString(svg);
  return Array.from(inert.body.childNodes);
}

function sanitizeElement(el: Element, localIDs: ReadonlySet<string>, useGraph: Map<string, string>): void {
  if (el.localName === "style") el.textContent = sanitizedMermaidCSS(el.textContent ?? "");
  el.classList.remove(...internalClasses);
  for (const { name, value } of Array.from(el.attributes)) {
    const low = name.toLowerCase();
    if (low.startsWith("on") || internalAttrs.has(low)) { el.removeAttribute(name); continue; }
    if (low === "href" || low === "xlink:href") {
      if (!isAllowedMermaidLink(el, value, localIDs, useGraph)) el.removeAttribute(name);
      continue;
    }
    let blocked = false;
    const cleaned = sanitizeCSSURLs(value, undefined, { ...mermaidCSSOptions, onBlocked: () => { blocked = true; } });
    if (blocked) el.removeAttribute(name);
    else if (cleaned !== value) el.setAttribute(name, cleaned);
  }
}

function isAllowedMermaidLink(el: Element, value: string, localIDs: ReadonlySet<string>, useGraph: Map<string, string>): boolean {
  const target = value.trim();
  if (target.startsWith("#")) {
    const id = target.slice(1);
    if (el.localName === "use") {
      if (!localIDs.has(id)) return false;
      const selfID = el.id || el.closest("[id]")?.id;
      if (selfID) {
        let cur: string | undefined = id;
        for (let depth = 0; depth < 16 && cur; depth += 1) {
          if (cur === selfID) return false;
          cur = useGraph.get(cur);
        }
        useGraph.set(selfID, id);
      }
    }
    return true;
  }
  return el.localName === "a" && /^https?:/i.test(target);
}

// --- Canonical-ID Memo & Coordinator ---

export class MermaidRenderMemo {
  private readonly entries = new Map<string, string>();
  constructor(readonly capacity = MERMAID_RENDER_CACHE_CAPACITY) {
    if (!Number.isInteger(capacity) || capacity < 1) throw new Error("Mermaid memo capacity must be a positive integer");
  }
  get size(): number { return this.entries.size; }
  get(source: string): string | undefined {
    const svg = this.entries.get(source);
    if (svg === undefined) return undefined;
    this.entries.delete(source);
    this.entries.set(source, svg);
    return svg;
  }
  set(source: string, svg: string): void {
    this.entries.delete(source);
    this.entries.set(source, svg);
    while (this.entries.size > this.capacity) {
      const oldest = this.entries.keys().next().value;
      if (oldest === undefined) break;
      this.entries.delete(oldest);
    }
  }
  clear(): void { this.entries.clear(); }
}

export class MermaidRenderCoordinator {
  private readonly memo: MermaidRenderMemo;
  private readonly inFlight = new Map<string, Promise<string>>();
  private readonly inFlightCap: number;
  private theme: string | undefined;
  private generation = 0;
  private nextSeq = 0;

  constructor(
    private readonly renderFn: (id: string, source: string) => Promise<MermaidRenderResult>,
    private readonly initFn: (config: MermaidInitialization) => void,
    capacity = MERMAID_RENDER_CACHE_CAPACITY,
  ) {
    this.memo = new MermaidRenderMemo(capacity);
    this.inFlightCap = capacity;
  }

  get cacheSize(): number { return this.memo.size; }
  get inFlightSize(): number { return this.inFlight.size; }

  initializeTheme(theme: string): boolean {
    if (theme === this.theme) return false;
    this.initFn({
      startOnLoad: false, securityLevel: "strict", suppressErrorRendering: true,
      secure: MERMAID_SECURE_KEYS, theme: theme === "dark" ? "dark" : "default",
    });
    this.theme = theme;
    this.generation += 1;
    this.memo.clear();
    this.inFlight.clear();
    return true;
  }

  descriptor(source: string, ordinal: number): MermaidBlockDescriptor {
    if (this.theme === undefined) throw new Error("Mermaid must be initialized before rendering");
    return { source, ordinal, themeGeneration: this.generation };
  }

  isCurrent(d: MermaidBlockDescriptor): boolean { return d.themeGeneration === this.generation; }

  cachedOutcome(d: MermaidBlockDescriptor): MermaidBlockOutcome | undefined {
    if (!this.isCurrent(d) || d.source.includes(CANONICAL_RENDER_ID)) return undefined;
    const tpl = this.memo.get(d.source);
    return tpl === undefined ? undefined : { kind: "success", svg: instantiateSVG(tpl, d), fromCache: true };
  }

  async render(d: MermaidBlockDescriptor): Promise<MermaidBlockOutcome> {
    if (!this.isCurrent(d)) return { kind: "stale" };
    const hit = this.cachedOutcome(d);
    if (hit) return hit;

    const canonical = !d.source.includes(CANONICAL_RENDER_ID);
    const key = canonical ? `${d.themeGeneration}:${d.source}` : `${d.themeGeneration}:${d.ordinal}:${d.source}`;
    let promise = this.inFlight.get(key);
    if (!promise) {
      const renderID = canonical ? CANONICAL_RENDER_ID : `mermaid-${d.themeGeneration}-${this.nextSeq++}`;
      promise = this.renderFn(renderID, d.source).then((r) => sanitizeMermaidSVGString(r.svg));
      while (this.inFlight.size >= this.inFlightCap) {
        const oldest = this.inFlight.keys().next().value;
        if (oldest === undefined) break;
        this.inFlight.delete(oldest);
      }
      this.inFlight.set(key, promise);
    }
    try {
      const sanitized = await promise;
      if (!this.isCurrent(d)) return { kind: "stale" };
      if (canonical) {
        this.memo.set(d.source, sanitized);
        return { kind: "success", svg: instantiateSVG(sanitized, d), fromCache: false };
      }
      return { kind: "success", svg: sanitized, fromCache: false };
    } catch (error) {
      return this.isCurrent(d) ? { kind: "error", message: error instanceof Error ? error.message : String(error) } : { kind: "stale" };
    } finally {
      if (this.inFlight.get(key) === promise) this.inFlight.delete(key);
    }
  }
}

const instantiateSVG = (tpl: string, d: MermaidBlockDescriptor): string =>
  tpl.replaceAll(CANONICAL_RENDER_ID, `mermaid-${d.themeGeneration}-${d.ordinal}`);

// --- DOM Helpers ---

export type PreparedMermaidBlocks = ReadonlyArray<MermaidBlockDescriptor | undefined>;

export function markMermaidWrapperPending(wrapper: HTMLElement, d: MermaidBlockDescriptor): void {
  wrapper.classList.add("mermaid-rendered", "mermaid-pending");
  wrapper.dataset.mermaidSource = d.source;
  wrapper.dataset.mermaidOrdinal = String(d.ordinal);
  wrapper.dataset.mermaidGeneration = String(d.themeGeneration);
}

export function prepareMermaidBlocks(root: ParentNode, coord: MermaidRenderCoordinator, startOrdinal = 0): PreparedMermaidBlocks {
  const descriptors: Array<MermaidBlockDescriptor | undefined> = [];
  const blocks = Array.from(root.querySelectorAll<HTMLElement>("pre > code.language-mermaid, pre > code.lang-mermaid"));
  for (let i = 0; i < blocks.length; i += 1) {
    const code = blocks[i]!;
    const pre = code.closest("pre");
    if (!pre) continue;
    const ordinal = startOrdinal + i;
    const d = coord.descriptor(code.textContent ?? "", ordinal);
    const wrapper = (pre.ownerDocument ?? document).createElement("div");
    if (pre.dataset.line !== undefined) wrapper.dataset.line = pre.dataset.line; // BUG-06
    markMermaidWrapperPending(wrapper, d);
    pre.replaceWith(wrapper);
    descriptors[ordinal] = d;
  }
  return descriptors;
}

export function collectPendingMermaidWrapper(node: Node, pending: Set<HTMLElement>): void {
  if (node instanceof HTMLElement && node.classList.contains("mermaid-rendered") && node.classList.contains("mermaid-pending")) {
    pending.add(node);
  }
}

export function applyMermaidBlockOutcome(
  wrapper: HTMLElement, d: MermaidBlockDescriptor, outcome: MermaidBlockOutcome, alreadySanitized = false,
): boolean {
  if (outcome.kind === "stale" || !wrapper.classList.contains("mermaid-pending") ||
    wrapper.dataset.mermaidSource !== d.source || wrapper.dataset.mermaidOrdinal !== String(d.ordinal) ||
    wrapper.dataset.mermaidGeneration !== String(d.themeGeneration)) return false;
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
  liveRoot: HTMLElement, pendingWrappers: ReadonlySet<HTMLElement>,
  descriptors: PreparedMermaidBlocks, coord: MermaidRenderCoordinator,
): Promise<void> {
  const misses: Array<{ d: MermaidBlockDescriptor; wrapper: HTMLElement }> = [];
  for (const wrapper of pendingWrappers) {
    const ordinal = Number.parseInt(wrapper.dataset.mermaidOrdinal ?? "", 10);
    const d = descriptors[ordinal];
    if (!Number.isSafeInteger(ordinal) || !d || wrapper.dataset.mermaidSource !== d.source ||
      wrapper.dataset.mermaidGeneration !== String(d.themeGeneration)) continue;
    const cached = coord.cachedOutcome(d);
    if (cached) { if (liveRoot.contains(wrapper)) applyMermaidBlockOutcome(wrapper, d, cached, true); }
    else misses.push({ d, wrapper });
  }
  misses.sort((a, b) => a.d.ordinal - b.d.ordinal);
  for (const { d, wrapper } of misses) {
    const outcome = await coord.render(d);
    if (liveRoot.contains(wrapper)) applyMermaidBlockOutcome(wrapper, d, outcome, true);
  }
}

export async function rerenderVisibleMermaidBlocks(liveRoot: HTMLElement, coord: MermaidRenderCoordinator): Promise<void> {
  const descriptors: Array<MermaidBlockDescriptor | undefined> = [];
  const pending = new Set<HTMLElement>();
  for (const wrapper of liveRoot.querySelectorAll<HTMLElement>(".mermaid-rendered")) {
    const source = wrapper.dataset.mermaidSource;
    const ordinal = Number.parseInt(wrapper.dataset.mermaidOrdinal ?? "", 10);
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
  if (fromEl.classList.contains("mermaid-rendered") && !fromEl.classList.contains("mermaid-error") &&
    !fromEl.classList.contains("mermaid-pending") && toEl.classList.contains("mermaid-rendered") &&
    toEl.classList.contains("mermaid-pending") && fromEl.dataset.mermaidSource !== undefined &&
    fromEl.dataset.mermaidSource === toEl.dataset.mermaidSource &&
    fromEl.dataset.mermaidOrdinal === toEl.dataset.mermaidOrdinal &&
    fromEl.dataset.mermaidGeneration === toEl.dataset.mermaidGeneration) {
    if (toEl.dataset.line !== fromEl.dataset.line) {
      if (toEl.dataset.line === undefined) delete fromEl.dataset.line;
      else fromEl.dataset.line = toEl.dataset.line;
    }
    return false;
  }
  if (!fromEl.matches("pre code") || !toEl.matches("pre code")) return true;
  return fromEl.textContent !== toEl.textContent ||
    (fromEl.dataset.plainsongLanguage ?? languageClass(fromEl)) !== languageClass(toEl);
}

export function shouldUpdatePreviewChildren(fromEl: Element, toEl: Element): boolean {
  if (!(fromEl instanceof HTMLElement) || !(toEl instanceof HTMLElement)) return true;
  if (!toEl.classList.contains("mermaid-rendered") || !toEl.classList.contains("mermaid-pending")) return true;
  const svg = fromEl.firstElementChild;
  return !(svg?.localName === "svg" && svg.namespaceURI === "http://www.w3.org/2000/svg");
}
