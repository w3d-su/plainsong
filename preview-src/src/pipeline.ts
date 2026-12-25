import { frontmatterFromMarkdown } from "mdast-util-frontmatter";
import { gfmFromMarkdown } from "mdast-util-gfm";
import { mathFromMarkdown } from "mdast-util-math";
import { mdxFromMarkdown } from "mdast-util-mdx";
import { frontmatter } from "micromark-extension-frontmatter";
import { gfm } from "micromark-extension-gfm";
import { math } from "micromark-extension-math";
import { mdxjs } from "micromark-extension-mdxjs";
import rehypeSanitize from "rehype-sanitize";
import rehypeStringify from "rehype-stringify";
import remarkParse from "remark-parse";
import remarkRehype from "remark-rehype";
import { type Data, type Processor, unified } from "unified";
import type { VFile } from "vfile";
import type { PreviewFileKind, PreviewLineBreaks } from "./bridge";
import {
  expandMath,
  holeMarker,
  type MathRenderCache,
  type PreviewMathSlots,
  rehypeMathBlocks,
  requireWholeDocument,
  type SegmentHoleOptions,
  splitHoles,
} from "./math";
import { mdxSanitizeSchema, remarkMdxPlaceholders, type TreeNode } from "./mdx";
import { tryFastMarkdownSegment } from "./fast-markdown";
import { closerForOpenNode, type SegmentCloser } from "./segmented-render";

export const headingIDPrefix = "plainsong-heading-";
const segmentSentinel = "plainsongsegmentsentinel";

const blockTags = new Set([
  "address", "article", "aside", "blockquote", "dd", "details", "div", "dl", "dt",
  "figcaption", "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header",
  "hr", "li", "main", "ol", "p", "pre", "section", "table", "tbody", "td", "th",
  "thead", "tr", "ul",
]);
const droppedMdxTags = new Set(["base", "embed", "iframe", "link", "meta", "object", "path", "script", "style", "svg"]);

export function hasClosedFrontmatter(document: string): boolean {
  return closedFrontmatterEnd(document) !== undefined;
}

/** Zero-copy closed YAML frontmatter scanner matching micromark-extension-frontmatter (CRLF/CR/LF/EOF). */
export function closedFrontmatterEnd(doc: string): number | undefined {
  const open = /^\uFEFF?---[ \t]*(?:\r\n|\r|\n)/.exec(doc);
  if (!open) return undefined;
  let pos = open[0].length;
  while (pos < doc.length) {
    const nl = doc.indexOf("\n", pos);
    const cr = doc.indexOf("\r", pos);
    const end = nl === -1 ? (cr === -1 ? doc.length : cr) : cr === -1 ? nl : Math.min(nl, cr);
    const next = end >= doc.length ? doc.length : doc.charCodeAt(end) === 0x0d && doc.charCodeAt(end + 1) === 0x0a ? end + 2 : end + 1;
    if (/^---[ \t]*$/.test(doc.slice(pos, end))) return next;
    pos = next;
  }
  return undefined;
}

export const previewLineBreaks = (value: unknown): PreviewLineBreaks => (value === "preserve" ? "preserve" : "standard");

export class HeadingSlugAllocator {
  private readonly used = new Set<string>();
  next(base: string): string {
    let slug = base;
    let suffix = 0;
    while (this.used.has(slug)) slug = `${base}-${++suffix}`;
    this.used.add(slug);
    return slug;
  }
}

export const headingSlug = (text: string): string =>
  text.toLowerCase().replace(/[^\p{L}\p{N}\p{M}\s_-]/gu, "").replace(/[\s_-]+/gu, "-").replace(/^-+|-+$/gu, "");

export function scrollPreviewAnchor(root: HTMLElement, href: string): boolean {
  if (!href.startsWith("#")) return false;
  let anchor: string;
  try { anchor = decodeURIComponent(href.slice(1)); } catch { return true; }
  if (!anchor) { window.scrollTo({ top: 0, behavior: "auto" }); return true; }
  for (const id of [anchor, headingIDPrefix + anchor, "user-content-" + anchor]) {
    const target = root.ownerDocument.getElementById(id);
    if (target && root.contains(target)) { target.scrollIntoView({ block: "start", behavior: "auto" }); return true; }
  }
  return true;
}

export interface RenderedSegment {
  pieces: string[];
  hasBlocks: boolean;
  rootNodeCount?: number;
  headingSlugs: string[];
  mathCount: number;
  mathHTML: string[];
  hasMermaid: boolean;
  hasEsm: boolean;
  importsBindings: boolean;
}

export class SegmentBoundaryOpen extends Error {
  constructor(readonly closer?: SegmentCloser) { super("segment boundary inside an open construct"); }
}

export async function renderMarkdown(markdown: string, lineBreaks: PreviewLineBreaks = "standard"): Promise<string> {
  return (await renderWholeDocument("md", markdown, undefined, lineBreaks)).html;
}

export async function renderMdx(markdown: string, lineBreaks: PreviewLineBreaks = "standard"): Promise<string> {
  return (await renderWholeDocument("mdx", markdown, undefined, lineBreaks)).html;
}

export async function renderWholeDocument(
  fileKind: PreviewFileKind, text: string, slots?: PreviewMathSlots,
  lineBreaks: PreviewLineBreaks = "standard", mathCache?: MathRenderCache,
): Promise<{ html: string; requiresWhole: boolean }> {
  if (fileKind === "md") {
    const fast = tryFastMarkdownSegment(text, lineBreaks, mathCache);
    if (fast) {
      const slugs = new HeadingSlugAllocator();
      const ids = fast.headingSlugs.map((base) => headingIDPrefix + slugs.next(base));
      const { pieces, mathHTML } = fast;
      const out: string[] = [expandMath(pieces[0]!, mathHTML, slots)];
      for (let i = 1; i < pieces.length; i += 3) {
        const kind = pieces[i];
        const v = Number(pieces[i + 1]);
        out.push(kind === "H" ? (ids[v] ?? "") : String(v));
        out.push(expandMath(pieces[i + 2]!, mathHTML, slots));
      }
      return { html: out.join(""), requiresWhole: false };
    }
  }
  const p = pipelines(lineBreaks);
  const file = (fileKind === "md" ? p.markdown : p.mdx).processSync({ value: text, data: { mathCache } });
  return { html: expandMath(String(file), file.data.mathHTML ?? [], slots), requiresWhole: file.data.requiresWhole ?? false };
}

export function renderSegment(
  fileKind: PreviewFileKind, text: string, nextSegmentLine?: number,
  lineBreaks: PreviewLineBreaks = "standard", mathCache?: MathRenderCache,
): RenderedSegment {
  const p = pipelines(lineBreaks);
  const file = (fileKind === "md" ? p.markdownSegment : p.mdxSegment).processSync({
    value: nextSegmentLine === undefined ? text : text + segmentSentinel,
    data: { nextSegmentLine, mathCache },
  });
  return {
    pieces: splitHoles(String(file)),
    hasBlocks: file.data.hasBlocks ?? false,
    rootNodeCount: file.data.rootNodeCount,
    headingSlugs: file.data.headingSlugs ?? [],
    mathCount: file.data.mathCount ?? 0,
    mathHTML: file.data.mathHTML ?? [],
    hasMermaid: file.data.hasMermaid ?? false,
    hasEsm: file.data.hasEsm ?? false,
    importsBindings: file.data.importsBindings ?? false,
  };
}

type PipelineSet = ReturnType<typeof createPipelineSet>;
const pipelineSets: Partial<Record<PreviewLineBreaks, PipelineSet>> = {};
const pipelines = (lb: PreviewLineBreaks): PipelineSet => (pipelineSets[lb] ??= createPipelineSet(lb));

function createPipelineSet(lb: PreviewLineBreaks) {
  return {
    markdown: createProcessor("md", { holes: false }, lb),
    markdownSegment: createProcessor("md", { holes: true }, lb),
    mdx: createProcessor("mdx", { holes: false }, lb),
    mdxSegment: createProcessor("mdx", { holes: true }, lb),
  };
}

function createProcessor(fileKind: PreviewFileKind, options: SegmentHoleOptions, lineBreaks: PreviewLineBreaks) {
  const p = unified().use(remarkParse);
  if (fileKind === "mdx") p.use(remarkMdxParseOnly);
  p.use(remarkGfmAndMathParseOnly).use(remarkClosedFrontmatter).use(stripFrontmatter).use(remarkSegmentBoundary, options);
  if (lineBreaks === "preserve") p.use(remarkLineBreaks);
  if (fileKind === "mdx") p.use(remarkMdxPlaceholders);
  p.use(remarkRehype).use(rehypeRecordHasBlocks, options);
  if (fileKind === "mdx") p.use(rehypeDropUnsafeElements).use(rehypeSanitize, mdxSanitizeSchema);
  return p.use(rehypeHeadingAnchors, options).use(rehypeMathBlocks, options).use(rehypeSourceLinesAndCount, options).use(rehypeStringify);
}

function remarkMdxParseOnly(this: Processor) {
  const data = this.data();
  (data.micromarkExtensions ??= []).push(mdxjs());
  (data.fromMarkdownExtensions ??= []).push(mdxFromMarkdown());
}

function remarkGfmAndMathParseOnly(this: Processor) {
  const data = this.data();
  (data.micromarkExtensions ??= []).push(gfm(), math());
  (data.fromMarkdownExtensions ??= []).push(gfmFromMarkdown(), mathFromMarkdown());
}

type MicromarkExt = NonNullable<Data["micromarkExtensions"]>[number];

export function remarkClosedFrontmatter(this: Processor) {
  const data = this.data();
  const ext = frontmatter(["yaml"]);
  let closed = false;
  const flow: NonNullable<MicromarkExt["flow"]> = {};
  for (const [code, constructs] of Object.entries(ext.flow ?? {})) {
    flow[code] = [constructs ?? []].flat().map((c) => ({
      ...c,
      tokenize(effects, ok, nok) { return closed ? c.tokenize.call(this, effects, ok, nok) : nok; },
    }));
  }
  (data.micromarkExtensions ??= []).push({ ...ext, flow });
  (data.fromMarkdownExtensions ??= []).push(frontmatterFromMarkdown(["yaml"]));
  const parse = this.parser!;
  this.parser = (document, file) => { closed = hasClosedFrontmatter(document); return parse(document, file); };
}

function stripFrontmatter() {
  return (tree: TreeNode) => {
    if (tree.children) tree.children = tree.children.filter((c) => c.type !== "yaml" && c.type !== "toml");
  };
}

function remarkLineBreaks() {
  const re = /\r\n|\r|\n/;
  const split = (parent: TreeNode): void => {
    const children = parent.children;
    if (!children) return;
    let out: TreeNode[] | undefined;
    for (let i = 0; i < children.length; i += 1) {
      const child = children[i]!;
      if (child.type === "text" && child.value !== undefined && re.test(child.value)) {
        out ??= children.slice(0, i);
        const parts = child.value.split(re);
        for (let j = 0; j < parts.length; j += 1) {
          if (j > 0) out.push({ type: "break" });
          if (parts[j]) out.push({ type: "text", value: parts[j] });
        }
        continue;
      }
      const name = (child as { name?: string | null }).name;
      if (!((child.type === "mdxJsxFlowElement" || child.type === "mdxJsxTextElement") && (name === "pre" || name === "code"))) {
        split(child);
      }
      out?.push(child);
    }
    if (out) parent.children = out;
  };
  return (tree: TreeNode) => { split(tree); };
}

interface EsmNode { data?: { estree?: { body?: Array<{ type: string; specifiers?: unknown[] }> } } }

function remarkSegmentBoundary(options: SegmentHoleOptions) {
  return (tree: TreeNode, file: VFile) => {
    if (!options.holes) {
      if (String(file.value).includes("]:") && hasDefinition(tree)) requireWholeDocument(file, options, "definition");
      return;
    }
    const line = file.data.nextSegmentLine;
    if (line !== undefined) {
      const sentinel = tree.children?.at(-1);
      const text = sentinel?.children?.length === 1 ? sentinel.children[0] : undefined;
      if (sentinel?.type !== "paragraph" || text?.type !== "text" || text.value !== segmentSentinel ||
        sentinel.position?.start?.line !== line || sentinel.position.start.column !== 1) {
        const open = tree.children?.at(-1);
        throw new SegmentBoundaryOpen(open && closerForOpenNode(open.type, String(file.value), open.position?.start?.offset));
      }
      tree.children?.pop();
    }
    visitTree(tree, (node) => {
      if (node.type === "definition" || node.type === "footnoteDefinition") requireWholeDocument(file, options, node.type);
      if (node.type === "mdxjsEsm") {
        file.data.hasEsm = true;
        const body = (node as EsmNode).data?.estree?.body ?? [];
        if (body.some((s) => s.type === "ImportDeclaration" && (s.specifiers?.length ?? 0) > 0)) file.data.importsBindings = true;
      }
    });
  };
}

const hasDefinition = (n: TreeNode): boolean =>
  n.type === "definition" || n.type === "footnoteDefinition" || (n.children ?? []).some(hasDefinition);

function rehypeRecordHasBlocks(options: SegmentHoleOptions) {
  if (!options.holes) return;
  return (tree: TreeNode, file: VFile) => { file.data.hasBlocks = (tree.children?.length ?? 0) > 0; };
}

function rehypeDropUnsafeElements() {
  const prune = (n: TreeNode): void => {
    if (!n.children) return;
    n.children = n.children.filter((c) => c.type !== "element" || !c.tagName || !droppedMdxTags.has(c.tagName.toLowerCase()));
    for (const c of n.children) prune(c);
  };
  return (tree: TreeNode) => { prune(tree); };
}

function rehypeHeadingAnchors(options?: SegmentHoleOptions) {
  return (tree: TreeNode, file: VFile) => {
    const slugs = new HeadingSlugAllocator();
    const segmentSlugs: string[] = [];
    visitTree(tree, (node) => {
      if (node.type === "element" && /^h[1-6]$/u.test(node.tagName ?? "") && !node.properties?.id) {
        const base = headingSlug(textContent(node)) || "section";
        node.properties ??= {};
        if (options?.holes) { node.properties.id = holeMarker("H", segmentSlugs.length); segmentSlugs.push(base); }
        else node.properties.id = headingIDPrefix + slugs.next(base);
      }
    });
    if (options?.holes) file.data.headingSlugs = segmentSlugs;
  };
}

function rehypeSourceLinesAndCount(options: SegmentHoleOptions) {
  return (tree: TreeNode, file: VFile) => {
    if (options.holes) {
      const ch = tree.children ?? [];
      if (ch.length === 0 || (ch.every((n) => n.type === "element" || (n.type === "text" && n.value === "\n")) &&
        ch[0]?.type === "element" && ch[ch.length - 1]?.type === "element")) {
        file.data.rootNodeCount = ch.length;
      }
    }
    visitTree(tree, (node) => {
      if (node.type !== "element" || !node.tagName) return;
      const cls = node.properties?.className;
      if (options.holes && node.tagName === "code" && Array.isArray(cls) &&
        (cls.includes("language-mermaid") || cls.includes("lang-mermaid"))) {
        file.data.hasMermaid = true;
      }
      const line = node.position?.start?.line;
      if (line && blockTags.has(node.tagName) && node.properties?.dataLine === undefined) {
        (node.properties ??= {}).dataLine = options.holes ? holeMarker("L", line) : String(line);
      }
      const cb = taskListCheckbox(node);
      if (cb?.properties) { delete cb.properties.disabled; cb.properties.dataTaskCheckbox = "true"; }
    });
  };
}

function taskListCheckbox(node: TreeNode): TreeNode | undefined {
  if (node.tagName !== "li" || !Array.isArray(node.properties?.className) || !node.properties.className.includes("task-list-item")) return undefined;
  const isBox = (c: TreeNode | undefined) => c?.tagName === "input" && c.properties?.type === "checkbox";
  const first = node.children?.find((c) => c.type === "element");
  return isBox(first) ? first : isBox(first?.tagName === "p" ? first.children?.[0] : undefined) ? first!.children![0] : undefined;
}

const textContent = (n: TreeNode): string => (n.type === "text" ? n.value ?? "" : (n.children ?? []).map(textContent).join(""));
function visitTree(n: TreeNode, fn: (n: TreeNode) => void): void { fn(n); for (const c of n.children ?? []) visitTree(c, fn); }
