import { sanitizeMermaidSVGString } from "./mermaid-sanitize";

export const MERMAID_RENDER_CACHE_CAPACITY = 64,
  MERMAID_SCRIPT_SOURCE = "mermaid.js";
const CANONICAL_RENDER_ID = "plainsong-m-tpl";
/** Keys a diagram's frontmatter or `%%{init}%%` directive cannot set: Mermaid's defaults
 * plus `themeCSS`, which is appended unscoped to the diagram's stylesheet. */
export const MERMAID_SECURE_KEYS = [
  "secure",
  "securityLevel",
  "startOnLoad",
  "maxTextSize",
  "suppressErrorRendering",
  "maxEdges",
  "themeCSS",
] as const;

export interface MermaidInitialization {
  startOnLoad: false;
  securityLevel: "strict";
  suppressErrorRendering: true;
  secure: readonly string[];
  theme: "dark" | "default";
}
export interface MermaidRenderResult {
  svg: string;
}
/** The slice of the Mermaid API the preview uses. */
export interface MermaidAPI {
  initialize(configuration: MermaidInitialization): void;
  render(id: string, source: string): Promise<MermaidRenderResult>;
}
export interface MermaidBlockDescriptor {
  source: string;
  ordinal: number;
  themeGeneration: number;
}
export type MermaidBlockOutcome =
  | { kind: "success"; svg: string; fromCache: boolean }
  | { kind: "error"; message: string }
  | { kind: "stale" };
export type PreparedMermaidBlocks = ReadonlyArray<MermaidBlockDescriptor | undefined>;

declare global {
  interface Window {
    /** Set by `mermaid.js` (an IIFE built from `mermaid-entry.ts`) once it has run. */
    PlainsongMermaid?: { default: MermaidAPI };
  }
}

/** Mermaid and its dependencies are three quarters of the preview JavaScript, and most
 * documents have no diagram. They ship as a separate classic script that is loaded the
 * first time a diagram renders, so every WebView no longer parses them at start-up.
 *
 * Theme configuration may arrive before the script: the latest one is kept and applied
 * when it loads. A failed load rejects the pending renders (they become `.mermaid-error`,
 * like any render failure) and the next render tries again. */
export class LazyMermaid {
  private api?: MermaidAPI;
  private loading?: Promise<MermaidAPI>;
  private config?: MermaidInitialization;
  constructor(private readonly load: () => Promise<MermaidAPI>) {}
  get isLoaded(): boolean {
    return this.api !== undefined;
  }
  readonly initialize = (config: MermaidInitialization): void => {
    this.config = config;
    this.api?.initialize(config);
  };
  readonly render = async (id: string, source: string): Promise<MermaidRenderResult> => {
    if (!this.api) {
      this.loading ??= this.load().then(
        (api) => {
          if (this.config) api.initialize(this.config);
          this.api = api;
          return api;
        },
        (err: unknown) => {
          this.loading = undefined;
          throw err;
        },
      );
      await this.loading;
    }
    return this.api!.render(id, source);
  };
}

/** Loads `mermaid.js` next to the preview page with a classic script element. ES module
 * splitting is avoided on purpose: the preview is a file: URL, where module scripts are
 * subject to CORS. The page CSP (`script-src 'self'`) already admits sibling scripts. */
export function loadMermaidScript(doc: Document, source = MERMAID_SCRIPT_SOURCE): Promise<MermaidAPI> {
  const existing = doc.defaultView?.PlainsongMermaid?.default;
  if (existing) return Promise.resolve(existing);
  return new Promise((resolve, reject) => {
    const script = doc.createElement("script");
    script.src = source;
    script.async = true;
    const fail = () => {
      script.remove();
      reject(new Error("Mermaid failed to load"));
    };
    script.addEventListener("load", () => {
      const api = doc.defaultView?.PlainsongMermaid?.default;
      if (api) resolve(api);
      else fail();
    });
    script.addEventListener("error", fail);
    doc.head.append(script);
  });
}

// --- Canonical-ID Memo & Coordinator ---

function evictToCap<K, V>(map: Map<K, V>, cap: number): void {
  while (map.size > cap) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

export class MermaidRenderMemo {
  private readonly entries = new Map<string, string>();
  constructor(readonly capacity = MERMAID_RENDER_CACHE_CAPACITY) {
    if (!Number.isInteger(capacity) || capacity < 1)
      throw new Error("Mermaid memo capacity must be a positive integer");
  }
  get size(): number {
    return this.entries.size;
  }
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
    evictToCap(this.entries, this.capacity);
  }
  clear(): void {
    this.entries.clear();
  }
}

export class MermaidRenderCoordinator {
  private readonly memo: MermaidRenderMemo;
  private readonly inFlight = new Map<string, Promise<string>>();
  private readonly inFlightCap: number;
  private theme?: string;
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

  get cacheSize(): number {
    return this.memo.size;
  }
  get inFlightSize(): number {
    return this.inFlight.size;
  }
  isCurrent(d: MermaidBlockDescriptor): boolean {
    return d.themeGeneration === this.generation;
  }

  initializeTheme(theme: string): boolean {
    if (theme === this.theme) return false;
    this.initFn({
      startOnLoad: false,
      securityLevel: "strict",
      // A failed render otherwise leaves its error diagram in document.body.
      suppressErrorRendering: true,
      secure: MERMAID_SECURE_KEYS,
      theme: theme === "dark" ? "dark" : "default",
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
    const key = canonical
      ? `${d.themeGeneration}:${d.source}`
      : `${d.themeGeneration}:${d.ordinal}:${d.source}`;
    let promise = this.inFlight.get(key);
    if (!promise) {
      promise = this.renderFn(
        canonical ? CANONICAL_RENDER_ID : `mermaid-${d.themeGeneration}-${this.nextSeq++}`,
        d.source,
      ).then((r) => sanitizeMermaidSVGString(r.svg));
      evictToCap(this.inFlight, this.inFlightCap - 1);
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
      return this.isCurrent(d)
        ? { kind: "error", message: error instanceof Error ? error.message : String(error) }
        : { kind: "stale" };
    } finally {
      if (this.inFlight.get(key) === promise) this.inFlight.delete(key);
    }
  }
}

const instantiateSVG = (tpl: string, d: MermaidBlockDescriptor): string =>
  tpl.replaceAll(CANONICAL_RENDER_ID, `mermaid-${d.themeGeneration}-${d.ordinal}`);
