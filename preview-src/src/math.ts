import { toText } from "hast-util-to-text";
import katex from "katex";
import type { VFile } from "vfile";
import { escapeHtml, mathClasses, type TreeNode } from "./mdx";
import type { LinkDefinition } from "./document-labels";
import type { FootnoteSource } from "./footnotes";

/** Plugin option shared by the pipeline plugins that write markers. */
export interface SegmentHoleOptions {
  holes: boolean;
  /** Renders the footnote section alone, from the definitions and `footnoteRefs`. */
  footnotes?: boolean;
}
export type HoleKind = "L" | "M" | "H" | "N" | "S";
export type MathRenderCache = Map<string, string>;

export const holeMarker = (kind: HoleKind, value: number): string => `\u0000${kind}${value}\u0000`;
/** Splits serialized HTML into `[text, kind, value, text, kind, value, …, text]`. */
export const splitHoles = (html: string): string[] => html.split(/(?:&#x0;|\0)([LMHNS])(\d+)(?:&#x0;|\0)/u);
export const createMathCache = (): MathRenderCache => new Map();
/** Thrown in segment mode when only a whole-document render is exact. */
export class WholeDocumentRequired extends Error {
  constructor(reason: string) {
    super(`whole-document render required: ${reason}`);
  }
}

declare module "vfile" {
  interface DataMap {
    definitions?: LinkDefinition[];
    foundDefinitions?: LinkDefinition[];
    /** Labels of the document's footnotes that the segment may call. */
    footnoteLabels?: string[];
    /** The footnotes that the segment defines, and the labels it calls in order. */
    footnotes?: FootnoteSource[];
    footnoteRefs?: string[];
    nextSegmentLine?: number;
    hasBlocks?: boolean;
    rootNodeCount?: number;
    /** MDX: the segment has an HTML element that its author wrote. */
    hasAuthoredHTML?: boolean;
    mermaidCount?: number;
    hasEsm?: boolean;
    importsBindings?: boolean;
    /** Segment mode: base slugs of the generated heading IDs, in document order. */
    headingSlugs?: string[];
    mathHTML?: string[];
    mathCount?: number;
    mathCache?: MathRenderCache;
  }
}

// Shared KaTeX settings for both pipelines (docs/math plan §3.4):
// - trust:false keeps \url, \href, \includegraphics and \html* disabled.
// - htmlAndMathml keeps the MathML tree for assistive technology.
// - strict:"ignore" renders LaTeX-incompatible but renderable input (e.g. CJK
//   text in math mode) silently. "warn" only logs to the WKWebView console on
//   every debounced render and never reaches the preview.
// - maxExpand caps macro expansion; maxSize caps user-specified sizes in em.
// `renderKatexFormula` sets displayMode and throwOnError for each formula.
export const katexRenderOptions = {
  trust: false,
  output: "htmlAndMathml",
  strict: "ignore",
  maxExpand: 1000,
  maxSize: 20,
} as const;
const mathCacheLimit = 512;

/** Direct `katex.renderToString` + 512-entry LRU — skips rehype-katex's parse5 round-trip. */
export function renderKatexFormula(source: string, displayMode: boolean, cache?: MathRenderCache): string {
  const key = (displayMode ? "D:" : "I:") + source,
    cached = cache?.get(key);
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
  // An error message may quote half of a CRLF.
  if (out.includes("\r")) out = out.replace(/\r\n?/gu, "\n");
  if (out.includes("/>")) out = out.replace(/<path([^>]*)\/>/gu, "<path$1></path>");
  if (out.includes("&amp;")) out = out.replace(/&amp;/gu, "&#x26;");
  return out.includes("&lt;") ? out.replace(/&lt;/gu, "&#x3C;") : out;
}

export function formatMathErrorHint(error: unknown): string {
  const desc = (error instanceof Error ? error.message.replace(/^KaTeX parse error:\s*/u, "") : undefined)
    ?.replace(/ at position \d+:[\s\S]*$/u, "")
    .replace(/\u0332/gu, "")
    .trim();
  return !desc
    ? "KaTeX could not render this formula"
    : `KaTeX: ${desc.length <= 140 ? desc : `${desc.slice(0, 139)}…`}`;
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

export const expandMath = (html: string, fragments: readonly string[], slots?: PreviewMathSlots): string =>
  !fragments.length
    ? html
    : html.replace(/<span data-plainsong-math-slot="(\d+)"><\/span>/gu, (_, idx: string) => {
        const fragment = fragments[Number(idx)] ?? "";
        return slots ? slots.slot(fragment) : fragment;
      });

/** A `<br />` or a new block in authored math is a line break in the formula, as in rehype-katex. */
const formulaSource = (node: TreeNode): string =>
  toText(node as Parameters<typeof toText>[0], { whitespace: "pre" });

// KaTeX markup has no source position, which scroll sync needs. So every math
// node becomes a wrapper that holds a slot for its rendered formula:
// `pre > code.{language-math, math-display}` gets a `div.plainsong-math-block`
// (data-line/data-line-end kept from the source position) and inline
// `code.math-inline` gets a `span.plainsong-math-inline`. Each wrapper carries
// its formula's document order in `data-math-index`. Other elements with a math class
// come from an MDX author. Their whole text is one formula.
export function rehypeMathBlocks(options?: SegmentHoleOptions) {
  const holes = options?.holes ?? false;
  return (tree: TreeNode, file: VFile) => {
    const table = new MathFragmentTable(file.data.mathCache);
    let count = 0;
    const visit = (parent: TreeNode): void => {
      if (!parent.children) return;
      for (let i = 0; i < parent.children.length; i += 1) {
        const child = parent.children[i]!,
          display = displayMathCode(child);
        if (display)
          parent.children[i] = makeMathWrapper(child, formulaSource(display), true, count++, holes, table);
        else if (classNames(child).some((n) => mathClasses.has(n))) {
          const inDisplayMode = classNames(child).includes("math-display");
          parent.children[i] = makeMathWrapper(child, formulaSource(child), inDisplayMode, count++, holes, table);
        } else visit(child);
      }
    };
    visit(tree);
    file.data.mathHTML = table.html;
    file.data.mathCount = count;
  };
}

function makeMathWrapper(
  node: TreeNode,
  source: string,
  display: boolean,
  ordinal: number,
  holes: boolean,
  table: MathFragmentTable,
): TreeNode {
  const line = (v: number) => (holes ? holeMarker("L", v) : String(v)),
    isBlock = node.tagName === "pre";
  const properties: Record<string, unknown> = {
    className: [isBlock ? "plainsong-math-block" : "plainsong-math-inline"],
    dataMathIndex: holes ? holeMarker("M", ordinal) : String(ordinal),
  };
  if (node.position?.start?.line !== undefined) properties.dataLine = line(node.position.start.line);
  if (isBlock && node.position?.end?.line !== undefined)
    properties.dataLineEnd = line(node.position.end.line);
  return {
    type: "element",
    tagName: isBlock ? "div" : "span",
    properties,
    position: node.position,
    children: [
      {
        type: "element",
        tagName: "span",
        properties: { dataPlainsongMathSlot: String(table.add(source, display)) },
        children: [],
      },
    ],
  };
}

function displayMathCode(node: TreeNode): TreeNode | undefined {
  if (node.type !== "element" || node.tagName !== "pre") return undefined;
  const content = (node.children ?? []).filter((c) => c.type !== "text" || (c.value ?? "").trim() !== "");
  const code = content.length === 1 ? content[0] : undefined,
    names = code?.tagName === "code" ? classNames(code) : [];
  return names.includes("language-math") || names.includes("math-display") ? code : undefined;
}

const classNames = (node: TreeNode): unknown[] =>
  node.type === "element" && Array.isArray(node.properties?.className) ? node.properties.className : [];
const liveMath = new WeakMap<Element, string>();

function applyMathTemplates(entries: Iterable<[Element, string]>): void {
  const templates = new Map<string, HTMLTemplateElement>();
  for (const [el, html] of entries) {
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

export function hydrateMathSlots(root: ParentNode, slots?: PreviewMathSlots): void {
  if (!slots?.html.length) return;
  const pending: Array<[Element, string]> = [];
  for (const slot of Array.from(root.querySelectorAll<HTMLElement>("[data-plainsong-math-slot]"))) {
    const wrapper = slot.parentElement,
      html = slots.html[Number(slot.dataset.plainsongMathSlot)];
    if (wrapper && html !== undefined) pending.push([wrapper, html]);
    else slot.remove();
  }
  if (pending.length) applyMathTemplates(pending);
}

export class MathDOMPatch {
  private readonly nextMath = new WeakMap<Element, string>();
  private readonly changed = new Map<Element, string>();
  constructor(root: ParentNode, slots?: PreviewMathSlots) {
    if (!slots?.html.length) return;
    for (const slot of root.querySelectorAll<HTMLElement>("[data-plainsong-math-slot]")) {
      const wrapper = slot.parentElement,
        html = slots.html[Number(slot.dataset.plainsongMathSlot)];
      if (wrapper && html !== undefined) this.nextMath.set(wrapper, html);
      slot.remove();
    }
  }
  updateChildren(live: Element, next: Element): boolean {
    const html = this.nextMath.get(next);
    if (html === undefined) {
      liveMath.delete(live);
      return true;
    }
    if (liveMath.get(live) !== html) this.changed.set(live, html);
    return false;
  }
  added(node: Node): void {
    if (node.nodeType !== Node.ELEMENT_NODE) return;
    const html = this.nextMath.get(node as Element);
    if (html !== undefined) this.changed.set(node as Element, html);
  }
  finish(): void {
    if (this.changed.size) applyMathTemplates(this.changed);
  }
}
