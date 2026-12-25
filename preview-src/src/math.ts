import katex from "katex";
import type { VFile } from "vfile";
import { escapeHtml, type TreeNode } from "./mdx";

export interface SegmentHoleOptions { holes: boolean }
export type HoleKind = "L" | "M" | "H";
export type MathRenderCache = Map<string, string>;

export const holeMarker = (kind: HoleKind, value: number): string => `\u0000${kind}${value}\u0000`;
export const splitHoles = (html: string): string[] => html.split(/&#x0;([LMH])(\d+)&#x0;/u);
export const createMathCache = (): MathRenderCache => new Map();

export class WholeDocumentRequired extends Error {
  constructor(reason: string) { super(`whole-document render required: ${reason}`); }
}

export function requireWholeDocument(file: VFile, options: SegmentHoleOptions | undefined, reason: string): void {
  if (options?.holes) throw new WholeDocumentRequired(reason);
  file.data.requiresWhole = true;
}

declare module "vfile" {
  interface DataMap {
    requiresWhole?: boolean;
    nextSegmentLine?: number;
    hasBlocks?: boolean;
    rootNodeCount?: number;
    hasMermaid?: boolean;
    hasEsm?: boolean;
    importsBindings?: boolean;
    headingSlugs?: string[];
    mathHTML?: string[];
    mathCount?: number;
    mathCache?: MathRenderCache;
  }
}

export const katexRenderOptions = {
  trust: false,
  output: "htmlAndMathml",
  strict: "ignore",
  maxExpand: 1000,
  maxSize: 20,
} as const;

const mathCacheLimit = 512;

/** Direct `katex.renderToString` + 512-entry LRU — skips rehype-katex's 7.2x parse5 round-trip
 * while normalizing SVG/entity serialization to match `rehype-stringify` byte-for-byte. */
export function renderKatexFormula(source: string, displayMode: boolean, cache?: MathRenderCache): string {
  const key = (displayMode ? "D:" : "I:") + source;
  const cached = cache?.get(key);
  if (cached !== undefined) {
    cache!.delete(key);
    cache!.set(key, cached);
    return cached;
  }
  try {
    const html = normalizeKatexHTML(
      katex.renderToString(source, { ...katexRenderOptions, displayMode, throwOnError: true }),
    );
    if (cache) {
      cache.set(key, html);
      if (cache.size > mathCacheLimit) {
        const oldest = cache.keys().next().value;
        if (oldest !== undefined) cache.delete(oldest);
      }
    }
    return html;
  } catch (error) {
    let fallback: string;
    try {
      fallback = normalizeKatexHTML(
        katex.renderToString(source, { ...katexRenderOptions, displayMode, throwOnError: false }),
      );
    } catch {
      fallback = `<span class="katex-error" style="color:#cc0000" title="${escapeHtml(String(error))}">${escapeHtml(source)}</span>`;
    }
    return `${fallback}<span class="math-error-hint" role="note">${escapeHtml(formatMathErrorHint(error))}</span>`;
  }
}

function normalizeKatexHTML(html: string): string {
  let out = html;
  if (out.includes("/>")) out = out.replace(/<path([^>]*)\/>/gu, "<path$1></path>");
  if (out.includes("&amp;")) out = out.replace(/&amp;/gu, "&#x26;");
  if (out.includes("&lt;")) out = out.replace(/&lt;/gu, "&#x3C;");
  return out;
}

export function formatMathErrorHint(error: unknown): string {
  const raw = error instanceof Error ? error.message.replace(/^KaTeX parse error:\s*/u, "") : undefined;
  const desc = raw?.replace(/ at position \d+:[\s\S]*$/u, "").replace(/\u0332/gu, "").trim();
  if (!desc) return "KaTeX could not render this formula";
  return `KaTeX: ${desc.length <= 140 ? desc : `${desc.slice(0, 139)}…`}`;
}

export class MathFragmentTable {
  readonly html: string[] = [];
  private readonly byKey = new Map<string, number>();
  constructor(private readonly cache?: MathRenderCache) {}
  add(source: string, displayMode: boolean): number {
    const key = (displayMode ? "D:" : "I:") + source;
    let index = this.byKey.get(key);
    if (index === undefined) {
      index = this.html.length;
      this.html.push(renderKatexFormula(source, displayMode, this.cache));
      this.byKey.set(key, index);
    }
    return index;
  }
}

export class PreviewMathSlots {
  readonly html: string[] = [];
  private readonly byHTML = new Map<string, number>();
  slot(html: string): string {
    let index = this.byHTML.get(html);
    if (index === undefined) {
      index = this.html.length;
      this.html.push(html);
      this.byHTML.set(html, index);
    }
    return `<span data-plainsong-math-slot="${index}"></span>`;
  }
}

export function expandMath(html: string, fragments: readonly string[], slots?: PreviewMathSlots): string {
  if (!fragments.length) return html;
  return html.replace(/<span data-plainsong-math-slot="(\d+)"><\/span>/gu, (_, idx: string) => {
    const fragment = fragments[Number(idx)] ?? "";
    return slots ? slots.slot(fragment) : fragment;
  });
}

export function rehypeMathBlocks(options?: SegmentHoleOptions) {
  const holes = options?.holes ?? false;
  return (tree: TreeNode, file: VFile) => {
    const table = new MathFragmentTable(file.data.mathCache);
    let count = 0;
    const visit = (parent: TreeNode): void => {
      const children = parent.children;
      if (!children) return;
      for (let i = 0; i < children.length; i += 1) {
        const child = children[i]!;
        const display = displayMathCode(child);
        if (display) {
          children[i] = makeMathWrapper(child, extractText(display), true, count++, holes, table);
        } else if (isInlineMathCode(child)) {
          children[i] = makeMathWrapper(child, extractText(child), false, count++, holes, table);
        } else {
          visit(child);
        }
      }
    };
    visit(tree);
    file.data.mathHTML = table.html;
    file.data.mathCount = count;
  };
}

function makeMathWrapper(
  node: TreeNode, source: string, display: boolean, ordinal: number, holes: boolean, table: MathFragmentTable,
): TreeNode {
  const properties: Record<string, unknown> = {
    className: [display ? "plainsong-math-block" : "plainsong-math-inline"],
    dataMathIndex: holes ? holeMarker("M", ordinal) : String(ordinal),
  };
  const line = (v: number) => (holes ? holeMarker("L", v) : String(v));
  if (node.position?.start?.line !== undefined) properties.dataLine = line(node.position.start.line);
  if (display && node.position?.end?.line !== undefined) properties.dataLineEnd = line(node.position.end.line);
  return {
    type: "element",
    tagName: display ? "div" : "span",
    properties,
    position: node.position,
    children: [{ type: "element", tagName: "span", properties: { dataPlainsongMathSlot: String(table.add(source, display)) }, children: [] }],
  };
}

function displayMathCode(node: TreeNode): TreeNode | undefined {
  if (node.type !== "element" || node.tagName !== "pre") return undefined;
  const content = (node.children ?? []).filter((c) => c.type !== "text" || (c.value ?? "").trim() !== "");
  const code = content.length === 1 ? content[0] : undefined;
  if (code?.type !== "element" || code.tagName !== "code") return undefined;
  const cls = Array.isArray(code.properties?.className) ? code.properties.className : [];
  return cls.includes("language-math") || cls.includes("math-display") ? code : undefined;
}

function isInlineMathCode(node: TreeNode): boolean {
  return node.type === "element" && node.tagName === "code" &&
    Array.isArray(node.properties?.className) && node.properties.className.includes("math-inline");
}

function extractText(node: TreeNode): string {
  return node.type === "text" ? node.value ?? "" : (node.children ?? []).map(extractText).join("");
}

const liveMath = new WeakMap<Element, string>();

export function hydrateMathSlots(root: ParentNode, slots?: PreviewMathSlots): void {
  if (!slots?.html.length) return;
  const templates = new Map<string, HTMLTemplateElement>();
  for (const slot of Array.from(root.querySelectorAll<HTMLElement>("[data-plainsong-math-slot]"))) {
    const wrapper = slot.parentElement;
    const html = slots.html[Number(slot.dataset.plainsongMathSlot)];
    if (!wrapper || html === undefined) { slot.remove(); continue; }
    let tpl = templates.get(html);
    if (!tpl) {
      tpl = document.createElement("template");
      tpl.innerHTML = html;
      templates.set(html, tpl);
    }
    wrapper.replaceChildren(tpl.content.cloneNode(true));
    liveMath.set(wrapper, html);
  }
}

export class MathDOMPatch {
  private readonly nextMath = new WeakMap<Element, string>();
  private readonly changed = new Map<Element, string>();

  constructor(root: ParentNode, slots?: PreviewMathSlots) {
    if (!slots?.html.length) return;
    for (const slot of root.querySelectorAll<HTMLElement>("[data-plainsong-math-slot]")) {
      const wrapper = slot.parentElement;
      const html = slots.html[Number(slot.dataset.plainsongMathSlot)];
      if (wrapper && html !== undefined) this.nextMath.set(wrapper, html);
      slot.remove();
    }
  }

  updateChildren(live: Element, next: Element): boolean {
    const html = this.nextMath.get(next);
    if (html === undefined) { liveMath.delete(live); return true; }
    if (liveMath.get(live) !== html) this.changed.set(live, html);
    return false;
  }

  added(node: Node): void {
    if (node.nodeType !== Node.ELEMENT_NODE) return;
    const html = this.nextMath.get(node as Element);
    if (html !== undefined) this.changed.set(node as Element, html);
  }

  finish(): void {
    if (!this.changed.size) return;
    const templates = new Map<string, HTMLTemplateElement>();
    for (const [el, html] of this.changed) {
      let tpl = templates.get(html);
      if (!tpl) {
        tpl = document.createElement("template");
        tpl.innerHTML = html;
        templates.set(html, tpl);
      }
      el.replaceChildren(tpl.content.cloneNode(true));
      liveMath.set(el, html);
    }
  }
}
