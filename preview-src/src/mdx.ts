import { defaultSchema, type Options as SanitizeSchema } from "rehype-sanitize";
import type {
  MdxFlowExpression,
  MdxJsxAttribute,
  MdxJsxAttributeValueExpression,
  MdxJsxExpressionAttribute,
  MdxJsxFlowElement,
  MdxJsxTextElement,
  MdxTextExpression,
  MdxjsEsm,
} from "mdast-util-mdx";
import type { Position } from "unist";
import type { VFile } from "vfile";

export interface TreeNode {
  type: string;
  tagName?: string;
  value?: string;
  properties?: Record<string, unknown>;
  children?: TreeNode[];
  position?: Position;
  data?: { hName?: string; hProperties?: Record<string, unknown>; hChildren?: TreeNode[] };
}
export interface MdxErrorDetails {
  line?: number;
  message: string;
}

const componentPropLimit = 96,
  componentPropCountLimit = 4,
  esmPreviewLimit = 120,
  expressionPreviewLimit = 96;
const reservedAuthoredClasses = new Set([
  "task-list-item",
  "contains-task-list",
  "mermaid-rendered",
  "mermaid-pending",
  "mermaid-error",
  "mdx-error-banner",
  "preview-stale",
  "export-image-placeholder",
  "katex",
  "katex-display",
  "katex-error",
  "math-error-hint",
  "plainsong-math-block",
  "plainsong-math-inline",
]);
/** `<div className="math-display">` is typeset (`rehypeMathBlocks`). A class in an expression is not. */
export const mathClasses: ReadonlySet<unknown> = new Set(["math-inline", "math-display", "language-math"]);
const safeClassNameRule: [string, RegExp] = [
  "className",
  /^(?!(?:mermaid-(?:rendered|pending|error)|mdx-error-banner|preview-stale|export-image-placeholder|task-list-item|contains-task-list|katex(?:-(?:display|error))?|math-error-hint|plainsong-math-(?:block|inline))$)[A-Za-z0-9_-]+$/,
];
const unsafePreviewAttributes = new Set(["height", "style", "width"]);
const safeAttrs = (attrs: NonNullable<SanitizeSchema["attributes"]>[string] = []) =>
  attrs.filter((a) => {
    const n = Array.isArray(a) ? a[0] : a;
    return !(typeof n === "string" && unsafePreviewAttributes.has(n));
  });

// MathML an author may write by hand. KaTeX output does not pass through this schema.
const mathMLAttributes: Record<string, string[]> = {
  math: ["xmlns", "display", "overflow", "alttext"],
  mi: ["mathvariant"],
  mn: [],
  mo: ["stretchy", "fence", "lspace", "rspace", "separator"],
  mrow: [],
  mtext: [],
  msup: [],
  msub: [],
  msubsup: [],
  mfrac: ["linethickness"],
  mtable: ["rowspacing", "columnalign", "columnspacing"],
  mtr: [],
  mtd: [],
  mover: ["accent"],
  mstyle: ["scriptlevel", "displaystyle"],
  semantics: [],
  annotation: ["encoding"],
};

export const mdxSanitizeSchema: SanitizeSchema = {
  ...defaultSchema,
  required: { ...defaultSchema.required, input: { type: "checkbox" } },
  protocols: { ...defaultSchema.protocols, src: [...(defaultSchema.protocols?.src ?? []), "data"] },
  attributes: {
    ...defaultSchema.attributes,
    "*": [...safeAttrs(defaultSchema.attributes?.["*"]), safeClassNameRule, "ariaHidden"],
    a: [...safeAttrs(defaultSchema.attributes?.a), "href", "title"],
    code: [
      ...safeAttrs(defaultSchema.attributes?.code).filter(
        (a) => (typeof a === "string" ? a : a[0]) !== "className",
      ),
      safeClassNameRule,
    ],
    div: [...safeAttrs(defaultSchema.attributes?.div)],
    input: [...safeAttrs(defaultSchema.attributes?.input), ["type", "checkbox"], "checked", "disabled"],
    img: [...safeAttrs(defaultSchema.attributes?.img), "alt", "title"],
    li: [...safeAttrs(defaultSchema.attributes?.li)],
    span: [...safeAttrs(defaultSchema.attributes?.span), safeClassNameRule, "ariaHidden"],
    ...mathMLAttributes,
  },
  tagNames: [...(defaultSchema.tagNames ?? []), ...Object.keys(mathMLAttributes)],
};

export const remarkMdxPlaceholders = () => (tree: TreeNode, file: VFile) => {
  rewriteChildren(tree, file);
};
export const extractText = (node: TreeNode): string =>
  node.type === "text" ? (node.value ?? "") : (node.children ?? []).map(extractText).join("");

function rewriteChildren(parent: TreeNode, file: VFile): void {
  if (!parent.children) return;
  for (let i = 0; i < parent.children.length; i += 1) {
    const child = parent.children[i]!;
    rewriteChildren(child, file);
    const replacement = rewriteNode(child);
    if (replacement?.type === "mdxLowercaseElement") file.data.hasAuthoredHTML = true;
    if (replacement) parent.children[i] = replacement;
  }
}

function rewriteNode(node: TreeNode): TreeNode | undefined {
  switch (node.type) {
    case "mdxjsEsm":
      return hastNode(
        "mdxEsmPlaceholder",
        "div",
        { className: ["mdx-esm-placeholder"] },
        [
          {
            type: "text",
            value: `⟨${truncate(oneLine((node as MdxjsEsm & TreeNode).value), esmPreviewLimit)}⟩`,
          },
        ],
        node.position,
      );
    case "mdxFlowExpression":
      return hastNode(
        "mdxExpressionRow",
        "p",
        { className: ["mdx-expression-row"] },
        [expressionChip((node as MdxFlowExpression & TreeNode).value, node.position)],
        node.position,
      );
    case "mdxTextExpression":
      return expressionChip((node as MdxTextExpression & TreeNode).value, node.position);
    case "mdxJsxFlowElement":
      return elementPlaceholder(node as MdxJsxFlowElement & TreeNode, "flow");
    case "mdxJsxTextElement":
      return elementPlaceholder(node as MdxJsxTextElement & TreeNode, "text");
    default:
      return undefined;
  }
}

const expressionChip = (value: string, position?: Position): TreeNode =>
  hastNode(
    "mdxExpressionChip",
    "code",
    { className: ["mdx-expression-chip"] },
    [{ type: "text", value: `{${truncate(oneLine(value), expressionPreviewLimit)}}` }],
    position,
  );

function elementPlaceholder(
  node: (MdxJsxFlowElement | MdxJsxTextElement) & TreeNode,
  placement: "flow" | "text",
): TreeNode {
  const name = node.name ?? "Fragment";
  if (/^[a-z][\w.-]*$/u.test(name))
    return hastNode(
      "mdxLowercaseElement",
      name,
      lowercaseHtmlProperties(node.attributes),
      node.children as TreeNode[],
      node.position,
    );
  const tag = placement === "flow" ? "div" : "span",
    props = componentProps(node.attributes);
  const headerChildren: TreeNode[] = [
    hastNode(
      "mdxComponentName",
      "span",
      { className: ["mdx-component-name"] },
      [{ type: "text", value: name }],
      node.position,
    ),
  ];
  if (props)
    headerChildren.push(
      hastNode(
        "mdxComponentProps",
        "code",
        { className: ["mdx-component-props"] },
        [{ type: "text", value: props }],
        node.position,
      ),
    );
  const children: TreeNode[] = [
    hastNode(
      "mdxComponentHeader",
      tag,
      { className: ["mdx-component-header"] },
      headerChildren,
      node.position,
    ),
  ];
  if (node.children.length > 0)
    children.push(
      hastNode(
        "mdxComponentBody",
        tag,
        { className: ["mdx-component-body"] },
        node.children as TreeNode[],
        node.position,
      ),
    );
  return hastNode(
    "mdxComponentCard",
    tag,
    {
      className: [
        "mdx-component-card",
        placement === "flow" ? "mdx-component-card-flow" : "mdx-component-card-text",
      ],
    },
    children,
    node.position,
  );
}

function componentProps(attributes: Array<MdxJsxAttribute | MdxJsxExpressionAttribute>): string {
  const props = attributes
    .slice(0, componentPropCountLimit)
    .map((attr) =>
      attr.type === "mdxJsxExpressionAttribute"
        ? `{${truncate(oneLine(attr.value), 32)}}`
        : attr.value == null
          ? attr.name
          : typeof attr.value === "string"
            ? `${attr.name}="${truncate(oneLine(attr.value), 32)}"`
            : `${attr.name}={${truncate(oneLine(attr.value.value), 32)}}`,
    );
  if (attributes.length > componentPropCountLimit) props.push("...");
  return truncate(props.join(" "), componentPropLimit);
}

function lowercaseHtmlProperties(
  attributes: Array<MdxJsxAttribute | MdxJsxExpressionAttribute>,
): Record<string, unknown> {
  const properties: Record<string, unknown> = {};
  for (const attr of attributes) {
    if (attr.type === "mdxJsxExpressionAttribute") continue;
    const name = attr.name === "class" ? "className" : attr.name === "for" ? "htmlFor" : attr.name;
    if (
      !/^[A-Za-z][\w:.-]*$/u.test(name) ||
      /^on/i.test(name) ||
      name === "dangerouslySetInnerHTML" ||
      name === "style" ||
      name === "srcDoc"
    )
      continue;
    const raw =
      attr.value == null
        ? true
        : typeof attr.value === "string"
          ? attr.value
          : literalStringFromExpression(attr.value);
    const isReserved = (n: string): boolean =>
      reservedAuthoredClasses.has(n) || (typeof attr.value !== "string" && mathClasses.has(n));
    if (raw !== undefined)
      properties[name] =
        name === "className" && typeof raw === "string"
          ? raw.split(/\s+/u).filter((n) => n && !isReserved(n))
          : raw;
  }
  return properties;
}

/** Reads the parsed ESTree AST so `{"a" + "b"}` is never misread as a string literal. */
function literalStringFromExpression(value: MdxJsxAttributeValueExpression): string | undefined {
  const body = (
    value.data as
      | { estree?: { body?: Array<{ type?: string; expression?: { type?: string; value?: unknown } }> } }
      | undefined
  )?.estree?.body;
  const expr = body?.length === 1 && body[0]?.type === "ExpressionStatement" ? body[0].expression : undefined;
  // A NUL marks a hole in a segment (math.ts), so like in Markdown it cannot be in a text.
  return expr?.type === "Literal" && typeof expr.value === "string"
    ? expr.value.replaceAll("\0", "\uFFFD")
    : undefined;
}

const hastNode = (
  type: string,
  hName: string,
  hProperties: Record<string, unknown>,
  children: TreeNode[],
  position?: Position,
): TreeNode => ({ type, children, position, data: { hName, hProperties } });
const oneLine = (value: string): string => value.replace(/\s+/gu, " ").trim();
const truncate = (value: string, limit: number): string =>
  value.length <= limit ? value : `${value.slice(0, Math.max(0, limit - 1))}…`;
const finiteNum = (v: unknown): number | undefined =>
  typeof v === "number" && Number.isFinite(v) ? v : undefined;
const lineFromPlace = (place: unknown): number | undefined => {
  if (!place || typeof place !== "object") return undefined;
  const p = place as { line?: unknown; start?: { line?: unknown } };
  return finiteNum(p.line) ?? finiteNum(p.start?.line);
};

export function mdxErrorDetails(error: unknown): MdxErrorDetails {
  const c = error as {
    line?: unknown;
    reason?: unknown;
    message?: unknown;
    place?: unknown;
    position?: unknown;
  };
  const message =
    typeof c.reason === "string" ? c.reason : typeof c.message === "string" ? c.message : String(error);
  const m = /\((\d+):\d+(?:-\d+:\d+)?\)/u.exec(message);
  return {
    line:
      finiteNum(c.line) ??
      lineFromPlace(c.place) ??
      lineFromPlace(c.position) ??
      (m ? Number.parseInt(m[1]!, 10) : undefined),
    message,
  };
}

export const escapeHtml = (value: string): string =>
  value.replace(/[&<>"']/gu, (ch) =>
    ch === "&" ? "&amp;" : ch === "<" ? "&lt;" : ch === ">" ? "&gt;" : ch === '"' ? "&quot;" : "&#x27;",
  );
