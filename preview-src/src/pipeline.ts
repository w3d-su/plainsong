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
import type { PreviewFileKind } from "./bridge";
import { type LinkDefinition, remarkKnownDefinitions } from "./document-labels";
import { tryFastMarkdownSegment } from "./fast-markdown";
import { footnoteCallHoles, footnoteSources } from "./footnotes";
import { headingIDPrefix, headingSlug, HeadingSlugAllocator } from "./headings";
import { type PreviewLineBreaks, remarkLineBreaks } from "./line-breaks";
import {
  expandMath,
  holeMarker,
  type MathRenderCache,
  type PreviewMathSlots,
  rehypeMathBlocks,
  type SegmentHoleOptions,
  splitHoles,
} from "./math";
import { extractText, mdxSanitizeSchema, remarkMdxPlaceholders, type TreeNode } from "./mdx";
import { appendSegmentHTML, type RenderedSegment } from "./segment-assembly";
import { closerForOpenNode, type SegmentCloser } from "./segment-closers";

const segmentSentinel = "plainsongsegmentsentinel";
const blockTags = new Set([
  "address",
  "article",
  "aside",
  "blockquote",
  "dd",
  "details",
  "div",
  "dl",
  "dt",
  "figcaption",
  "figure",
  "footer",
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "header",
  "hr",
  "li",
  "main",
  "ol",
  "p",
  "pre",
  "section",
  "table",
  "tbody",
  "td",
  "th",
  "thead",
  "tr",
  "ul",
]);
const droppedMdxTags = new Set([
  "base",
  "embed",
  "iframe",
  "link",
  "meta",
  "object",
  "path",
  "script",
  "style",
  "svg",
]);

/** Whether `remark-frontmatter` reads a YAML block at the start of `document`. */
export const hasClosedFrontmatter = (document: string): boolean =>
  closedFrontmatterEnd(document) !== undefined;
/** Zero-copy closed YAML frontmatter scanner matching micromark-extension-frontmatter (CRLF/CR/LF/EOF). */
export function closedFrontmatterEnd(doc: string): number | undefined {
  const open = /^\uFEFF?---[ \t]*(?:\r\n|\r|\n)/.exec(doc);
  if (!open) return undefined;
  for (let pos = open[0].length; pos < doc.length;) {
    const nl = doc.indexOf("\n", pos),
      cr = doc.indexOf("\r", pos);
    const end = nl === -1 ? (cr === -1 ? doc.length : cr) : cr === -1 ? nl : Math.min(nl, cr);
    const next =
      end >= doc.length
        ? doc.length
        : doc.charCodeAt(end) === 0x0d && doc.charCodeAt(end + 1) === 0x0a
          ? end + 2
          : end + 1;
    if (/^---[ \t]*$/.test(doc.slice(pos, end))) return next;
    pos = next;
  }
  return undefined;
}

/** Thrown when a construct in the segment is still open where the next one starts.
 * `closer` says how the construct ends, when it is one that can be found by text. */
export class SegmentBoundaryOpen extends Error {
  constructor(readonly closer?: SegmentCloser) {
    super("segment boundary inside an open construct");
  }
}

export const renderMarkdown = async (
  markdown: string,
  lineBreaks: PreviewLineBreaks = "standard",
): Promise<string> => renderWholeDocument("md", markdown, undefined, lineBreaks);
export const renderMdx = async (
  markdown: string,
  lineBreaks: PreviewLineBreaks = "standard",
): Promise<string> => renderWholeDocument("mdx", markdown, undefined, lineBreaks);

export function renderWholeDocument(
  fileKind: PreviewFileKind,
  text: string,
  slots?: PreviewMathSlots,
  lineBreaks: PreviewLineBreaks = "standard",
  mathCache?: MathRenderCache,
): string {
  const fast = tryFastMarkdownSegment(text, lineBreaks, mathCache, fileKind);
  if (fast) {
    const slugs = new HeadingSlugAllocator(),
      out: string[] = [];
    appendSegmentHTML(
      out,
      fast,
      1,
      fast.headingSlugs.map((b) => headingIDPrefix + slugs.next(b)),
      0,
      slots,
    );
    return out.join("");
  }
  const p = pipelines(lineBreaks),
    file = (fileKind === "md" ? p.markdown : p.mdx).processSync({ value: text, data: { mathCache } });
  return expandMath(String(file), file.data.mathHTML ?? [], slots);
}

/**
 * Renders `text` in segment mode. When another segment follows, pass the segment-relative
 * line it starts on: the text is parsed with a sentinel paragraph on that line, which must
 * come back as a top-level paragraph of its own, proving that nothing was left open.
 * The line is one more than the number of line feeds in `text`.
 * Throws `SegmentBoundaryOpen`, `WholeDocumentRequired`, or a parse error.
 */
export function renderSegment(
  fileKind: PreviewFileKind,
  text: string,
  nextSegmentLine?: number,
  lineBreaks: PreviewLineBreaks = "standard",
  mathCache?: MathRenderCache,
  definitions: LinkDefinition[] = [],
  footnoteLabels: string[] = [],
): RenderedSegment {
  const p = pipelines(lineBreaks);
  const file = (fileKind === "md" ? p.markdownSegment : p.mdxSegment).processSync({
    value: nextSegmentLine === undefined ? text : text + segmentSentinel,
    data: { nextSegmentLine, mathCache, definitions, footnoteLabels },
  });
  return renderedSegment(file);
}

/** The footnote section for the calls `footnoteRefs`. `text` holds the definitions only. */
export function renderFootnoteSection(
  fileKind: PreviewFileKind,
  text: string,
  footnoteRefs: string[],
  lineBreaks: PreviewLineBreaks,
  mathCache: MathRenderCache,
  definitions: LinkDefinition[],
): RenderedSegment {
  const p = pipelines(lineBreaks);
  const file = (fileKind === "md" ? p.markdownFootnotes : p.mdxFootnotes).processSync({
    value: text,
    data: { mathCache, definitions, footnoteRefs },
  });
  return { ...renderedSegment(file), footnoteRefs: undefined, isFootnoteSection: true };
}

function renderedSegment(file: VFile): RenderedSegment {
  return {
    definitions: file.data.foundDefinitions?.length ? file.data.foundDefinitions : undefined,
    footnotes: file.data.footnotes,
    footnoteRefs: file.data.footnoteRefs,
    pieces: splitHoles(String(file)),
    hasBlocks: file.data.hasBlocks ?? false,
    rootNodeCount: file.data.hasAuthoredHTML ? parsedRootNodeCount(String(file)) : file.data.rootNodeCount,
    headingSlugs: file.data.headingSlugs ?? [],
    mathCount: file.data.mathCount ?? 0,
    mathHTML: file.data.mathHTML ?? [],
    mermaidCount: file.data.mermaidCount ?? 0,
    hasEsm: file.data.hasEsm ?? false,
    importsBindings: file.data.importsBindings ?? false,
  };
}

/** Authored HTML can parse into other nodes than the tree has: a `<div>` ends the `<p>` around it, and the
 * newlines beside a dropped element join. Undefined when a neighbor's newline would join them too. */
function parsedRootNodeCount(html: string): number | undefined {
  const { body } = document.implementation.createHTMLDocument("");
  body.innerHTML = html;
  const ends = [body.firstChild, body.lastChild];
  return ends.every((node) => node === null || node instanceof Element) ? body.childNodes.length : undefined;
}

type Proc = ReturnType<typeof createProcessor>;
/** Each line-break setting gets its pipelines the first time a render asks for them. */
type PipelineName = `${"markdown" | "mdx"}${"" | "Segment" | "Footnotes"}`;
const pipelineSets: Partial<Record<PreviewLineBreaks, Record<PipelineName, Proc>>> = {};
const pipelines = (lb: PreviewLineBreaks) =>
  (pipelineSets[lb] ??= {
    markdown: createProcessor("md", { holes: false }, lb),
    markdownSegment: createProcessor("md", { holes: true }, lb),
    markdownFootnotes: createProcessor("md", { holes: true, footnotes: true }, lb),
    mdx: createProcessor("mdx", { holes: false }, lb),
    mdxSegment: createProcessor("mdx", { holes: true }, lb),
    mdxFootnotes: createProcessor("mdx", { holes: true, footnotes: true }, lb),
  });

function createProcessor(
  fileKind: PreviewFileKind,
  options: SegmentHoleOptions,
  lineBreaks: PreviewLineBreaks,
) {
  const p = unified()
    .use(remarkParse)
    .use(remarkExtensions, { mdx: fileKind === "mdx" })
    .use(remarkClosedFrontmatter)
    .use(remarkKnownDefinitions)
    .use(stripFrontmatter)
    .use(remarkSegmentBoundary, options);
  p.use(remarkLineBreaks, lineBreaks);
  if (fileKind === "mdx") p.use(remarkMdxPlaceholders);
  const handlers = options.holes && !options.footnotes ? { footnoteReference: footnoteCallHoles } : undefined;
  p.use(remarkRehype, { handlers }).use(rehypeRecordHasBlocks, options);
  if (fileKind === "mdx") p.use(rehypeDropUnsafeElements).use(rehypeSanitize, mdxSanitizeSchema);
  return p
    .use(rehypeHeadingAnchors, options)
    .use(rehypeMathBlocks, options)
    .use(rehypeSourceLinesAndCount, options)
    .use(rehypeStringify);
}

function remarkExtensions(this: Processor, options: { mdx: boolean }) {
  const data = this.data(),
    mm = (data.micromarkExtensions ??= []),
    fm = (data.fromMarkdownExtensions ??= []);
  if (options.mdx) {
    mm.push(mdxjs());
    fm.push(mdxFromMarkdown());
  }
  mm.push(gfm(), math());
  fm.push(gfmFromMarkdown(), mathFromMarkdown());
}

type MicromarkExt = NonNullable<Data["micromarkExtensions"]>[number];

/**
 * `remark-frontmatter` for YAML, enabled per document only when its block closes.
 *
 * The extension's construct is `concrete`: while it looks for a closing fence, the document
 * tokenizer opens no containers. An unclosed opener fails only at the end of the document,
 * after every list and block quote in it was read as paragraph text. Gated off, the opener
 * is the thematic break CommonMark makes of it.
 */
export function remarkClosedFrontmatter(this: Processor) {
  const data = this.data(),
    ext = frontmatter(["yaml"]),
    flow: NonNullable<MicromarkExt["flow"]> = {};
  let closed = false;
  for (const [code, constructs] of Object.entries(ext.flow ?? {})) {
    flow[code] = [constructs ?? []].flat().map((c) => ({
      ...c,
      tokenize(effects, ok, nok) {
        return closed ? c.tokenize.call(this, effects, ok, nok) : nok;
      },
    }));
  }
  (data.micromarkExtensions ??= []).push({ ...ext, flow });
  (data.fromMarkdownExtensions ??= []).push(frontmatterFromMarkdown(["yaml"]));
  const parse = this.parser!;
  this.parser = (document, file) => {
    closed = hasClosedFrontmatter(document);
    return parse(document, file);
  };
}

const stripFrontmatter = () => (tree: TreeNode) => {
  if (tree.children) tree.children = tree.children.filter((c) => c.type !== "yaml" && c.type !== "toml");
};

interface EsmNode {
  data?: { estree?: { body?: Array<{ type: string; specifiers?: unknown[] }> } };
}

/** Segment mode: checks and removes the sentinel and records the segment's footnotes and ESM. */
function remarkSegmentBoundary(options: SegmentHoleOptions) {
  if (!options.holes) return undefined;
  return (tree: TreeNode, file: VFile) => {
    if (options.footnotes) {
      const calls = file.data.footnoteRefs!.map((identifier) => ({ type: "footnoteReference", identifier }));
      tree.children?.unshift({ type: "paragraph", children: calls });
      return;
    }
    const line = file.data.nextSegmentLine;
    let end = String(file.value).length;
    if (line !== undefined) {
      const sentinel = tree.children?.at(-1),
        text = sentinel?.children?.length === 1 ? sentinel.children[0] : undefined;
      if (
        sentinel?.type !== "paragraph" ||
        text?.type !== "text" ||
        text.value !== segmentSentinel ||
        sentinel.position?.start?.line !== line ||
        sentinel.position.start.column !== 1
      ) {
        throw new SegmentBoundaryOpen(
          sentinel && closerForOpenNode(sentinel.type, String(file.value), sentinel.position?.start?.offset),
        );
      }
      tree.children?.pop();
      end -= segmentSentinel.length;
    }
    if (String(file.value).includes("]:"))
      file.data.footnotes = footnoteSources(tree, String(file.value).slice(0, end).replace(/^\uFEFF/u, ""));
    visitTree(tree, (node) => {
      if (node.type === "mdxjsEsm") {
        file.data.hasEsm = true;
        if (
          ((node as EsmNode).data?.estree?.body ?? []).some(
            (s) => s.type === "ImportDeclaration" && (s.specifiers?.length ?? 0) > 0,
          )
        )
          file.data.importsBindings = true;
      }
    });
  };
}

const rehypeRecordHasBlocks = (options: SegmentHoleOptions) =>
  options.holes
    ? (tree: TreeNode, file: VFile) => {
        // No section follows when every call is like `![ ^x]`, which has a number but no definition.
        if (options.footnotes) tree.children = tree.children?.filter((n) => n.tagName === "section");
        file.data.hasBlocks = (tree.children?.length ?? 0) > 0;
      }
    : undefined;
const rehypeDropUnsafeElements = () => (tree: TreeNode) => {
  const prune = (n: TreeNode): void => {
    if (!n.children) return;
    n.children = n.children.filter(
      (c) => c.type !== "element" || !c.tagName || !droppedMdxTags.has(c.tagName.toLowerCase()),
    );
    for (const c of n.children) prune(c);
  };
  prune(tree);
};

function rehypeHeadingAnchors(options?: SegmentHoleOptions) {
  return (tree: TreeNode, file: VFile) => {
    const slugs = new HeadingSlugAllocator(),
      segmentSlugs: string[] = [];
    visitTree(tree, (node) => {
      if (node.type === "element" && /^h[1-6]$/u.test(node.tagName ?? "") && !node.properties?.id) {
        const text = extractText(node),
          base = text.includes("\0") ? text : headingSlug(text) || "section";
        node.properties ??= {};
        if (options?.holes) {
          // Deduplication depends on every earlier heading; assembly allocates it.
          node.properties.id = holeMarker("H", segmentSlugs.length);
          segmentSlugs.push(base);
        } else node.properties.id = headingIDPrefix + slugs.next(base);
      }
    });
    if (options?.holes) file.data.headingSlugs = segmentSlugs;
  };
}

function rehypeSourceLinesAndCount(options: SegmentHoleOptions) {
  return (tree: TreeNode, file: VFile) => {
    if (options.holes) {
      const ch = tree.children ?? [];
      if (
        ch.length === 0 ||
        (ch.every((n) => n.type === "element" || (n.type === "text" && n.value === "\n")) &&
          ch[0]?.type === "element" &&
          ch[ch.length - 1]?.type === "element")
      )
        file.data.rootNodeCount = ch.length;
    }
    visitTree(tree, (node) => {
      if (node.type !== "element" || !node.tagName) return;
      const line = node.position?.start?.line;
      if (options.holes && node.tagName === "pre")
        file.data.mermaidCount =
          (file.data.mermaidCount ?? 0) + (node.children ?? []).filter(isMermaidCode).length;
      if (line && blockTags.has(node.tagName) && node.properties?.dataLine === undefined)
        (node.properties ??= {}).dataLine = options.holes ? holeMarker("L", line) : String(line);
      const cb = taskListCheckbox(node);
      if (cb?.properties) {
        delete cb.properties.disabled;
        cb.properties.dataTaskCheckbox = "true";
      }
    });
  };
}

function isMermaidCode(node: TreeNode): boolean {
  const classes = node.properties?.className;
  return (
    node.tagName === "code" &&
    Array.isArray(classes) &&
    (classes.includes("language-mermaid") || classes.includes("lang-mermaid"))
  );
}

/** The checkbox remark-gfm put first in a task list item (inside its paragraph when loose). */
function taskListCheckbox(node: TreeNode): TreeNode | undefined {
  if (
    node.tagName !== "li" ||
    !Array.isArray(node.properties?.className) ||
    !node.properties.className.includes("task-list-item")
  )
    return undefined;
  const isBox = (c: TreeNode | undefined) => c?.tagName === "input" && c.properties?.type === "checkbox";
  const first = node.children?.find((c) => c.type === "element");
  return isBox(first)
    ? first
    : isBox(first?.tagName === "p" ? first.children?.[0] : undefined)
      ? first!.children![0]
      : undefined;
}

function visitTree(n: TreeNode, fn: (n: TreeNode) => void): void {
  fn(n);
  for (const c of n.children ?? []) visitTree(c, fn);
}
