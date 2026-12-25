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

export interface TreeNode {
  type: string;
  tagName?: string;
  value?: string;
  properties?: Record<string, unknown>;
  children?: TreeNode[];
  position?: Position;
  data?: {
    hName?: string;
    hProperties?: Record<string, unknown>;
    hChildren?: TreeNode[];
  };
}

export interface MdxErrorDetails { line?: number; message: string }

const componentPropLimit = 96;
const componentPropCountLimit = 4;
const esmPreviewLimit = 120;
const expressionPreviewLimit = 96;

// Internal preview/math/export classes that authored MDX content must never claim.
const reservedAuthoredClasses = new Set([
  "task-list-item", "contains-task-list",
  "mermaid-rendered", "mermaid-pending", "mermaid-error",
  "mdx-error-banner", "preview-stale", "export-image-placeholder",
  "math-inline", "math-display", "language-math",
  "katex", "katex-display", "katex-error", "math-error-hint",
  "plainsong-math-block", "plainsong-math-inline",
]);

// `rehype-sanitize` runs BEFORE KaTeX, so no MathML tags belong in the user schema.
// `task-list-item`/`contains-task-list` stay allowed on `li`/`ul` via defaultSchema for
// remark-gfm, while `authoredClassNames` strips them from authored JSX before remark-rehype.
const safeClassNameRule: [string, RegExp] = [
  "className",
  /^(?!(?:mermaid-(?:rendered|pending|error)|mdx-error-banner|preview-stale|export-image-placeholder|task-list-item|contains-task-list|katex(?:-(?:display|error))?|math-error-hint|plainsong-math-(?:block|inline))$)[A-Za-z0-9_-]+$/,
];
const unsafePreviewAttributes = new Set(["height", "style", "width"]);

function safeAttrs(
  attributes: NonNullable<SanitizeSchema["attributes"]>[string] = [],
): NonNullable<SanitizeSchema["attributes"]>[string] {
  return attributes.filter((attr) => {
    const name = Array.isArray(attr) ? attr[0] : attr;
    return !(typeof name === "string" && unsafePreviewAttributes.has(name));
  });
}

export const mdxSanitizeSchema: SanitizeSchema = {
  ...defaultSchema,
  required: { ...defaultSchema.required, input: { type: "checkbox" } },
  protocols: { ...defaultSchema.protocols, src: [...(defaultSchema.protocols?.src ?? []), "data"] },
  attributes: {
    ...defaultSchema.attributes,
    "*": [...safeAttrs(defaultSchema.attributes?.["*"]), safeClassNameRule, "ariaHidden"],
    a: [...safeAttrs(defaultSchema.attributes?.a), "href", "title"],
    code: [
      ...safeAttrs(defaultSchema.attributes?.code).filter((a) => (typeof a === "string" ? a : a[0]) !== "className"),
      safeClassNameRule,
    ],
    div: [...safeAttrs(defaultSchema.attributes?.div)],
    input: [...safeAttrs(defaultSchema.attributes?.input), ["type", "checkbox"], "checked", "disabled"],
    img: [...safeAttrs(defaultSchema.attributes?.img), "alt", "title"],
    li: [...safeAttrs(defaultSchema.attributes?.li)],
    span: [...safeAttrs(defaultSchema.attributes?.span), safeClassNameRule, "ariaHidden"],
  },
};

export function remarkMdxPlaceholders() {
  return (tree: TreeNode) => { rewriteChildren(tree); };
}

function rewriteChildren(parent: TreeNode): void {
  if (!parent.children) return;
  for (let i = 0; i < parent.children.length; i += 1) {
    const child = parent.children[i]!;
    rewriteChildren(child);
    const replacement = rewriteNode(child);
    if (replacement) parent.children[i] = replacement;
  }
}

function rewriteNode(node: TreeNode): TreeNode | undefined {
  switch (node.type) {
    case "mdxjsEsm": {
      const esm = node as MdxjsEsm & TreeNode;
      return hastNode("mdxEsmPlaceholder", "div", { className: ["mdx-esm-placeholder"] },
        [{ type: "text", value: `⟨${truncate(oneLine(esm.value), esmPreviewLimit)}⟩` }], node.position);
    }
    case "mdxFlowExpression": {
      const expr = node as MdxFlowExpression & TreeNode;
      return hastNode("mdxExpressionRow", "p", { className: ["mdx-expression-row"] },
        [expressionChip(expr.value, node.position)], node.position);
    }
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

function expressionChip(value: string, position?: Position): TreeNode {
  return hastNode("mdxExpressionChip", "code", { className: ["mdx-expression-chip"] },
    [{ type: "text", value: `{${truncate(oneLine(value), expressionPreviewLimit)}}` }], position);
}

function elementPlaceholder(
  node: (MdxJsxFlowElement | MdxJsxTextElement) & TreeNode,
  placement: "flow" | "text",
): TreeNode {
  const name = node.name ?? "Fragment";
  if (/^[a-z][\w.-]*$/u.test(name)) {
    return hastNode("mdxLowercaseElement", name, lowercaseHtmlProperties(node.attributes),
      node.children as TreeNode[], node.position);
  }
  const tag = placement === "flow" ? "div" : "span";
  const props = componentProps(node.attributes);
  const headerChildren: TreeNode[] = [
    hastNode("mdxComponentName", "span", { className: ["mdx-component-name"] },
      [{ type: "text", value: name }], node.position),
  ];
  if (props) {
    headerChildren.push(hastNode("mdxComponentProps", "code", { className: ["mdx-component-props"] },
      [{ type: "text", value: props }], node.position));
  }
  const children: TreeNode[] = [
    hastNode("mdxComponentHeader", tag, { className: ["mdx-component-header"] }, headerChildren, node.position),
  ];
  if (node.children.length > 0) {
    children.push(hastNode("mdxComponentBody", tag, { className: ["mdx-component-body"] },
      node.children as TreeNode[], node.position));
  }
  return hastNode("mdxComponentCard", tag, {
    className: ["mdx-component-card", placement === "flow" ? "mdx-component-card-flow" : "mdx-component-card-text"],
  }, children, node.position);
}

function componentProps(attributes: Array<MdxJsxAttribute | MdxJsxExpressionAttribute>): string {
  const props = attributes.slice(0, componentPropCountLimit).map((attr) => {
    if (attr.type === "mdxJsxExpressionAttribute") return `{${truncate(oneLine(attr.value), 32)}}`;
    if (attr.value === null || attr.value === undefined) return attr.name;
    if (typeof attr.value === "string") return `${attr.name}="${truncate(oneLine(attr.value), 32)}"`;
    return `${attr.name}={${truncate(oneLine(attr.value.value), 32)}}`;
  });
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
    if (!/^[A-Za-z][\w:.-]*$/u.test(name) || /^on/i.test(name) ||
      name === "dangerouslySetInnerHTML" || name === "style" || name === "srcDoc") {
      continue;
    }
    const value = attr.value;
    if (value === null || value === undefined) {
      properties[name] = true;
    } else if (typeof value === "string") {
      properties[name] = name === "className" ? authoredClassNames(value) : value;
    } else {
      const literal = literalStringFromExpression(value);
      if (literal !== undefined) {
        properties[name] = name === "className" ? authoredClassNames(literal) : literal;
      }
    }
  }
  return properties;
}

function authoredClassNames(value: string): string[] {
  return value.split(/\s+/u).filter((name) => name && !reservedAuthoredClasses.has(name));
}

/** Reads the parsed ESTree AST so `{"a" + "b"}` is never misread as a string literal. */
function literalStringFromExpression(value: MdxJsxAttributeValueExpression): string | undefined {
  const body = (value.data as { estree?: { body?: Array<{ type?: string; expression?: { type?: string; value?: unknown } }> } } | undefined)
    ?.estree?.body;
  if (body?.length === 1 && body[0]?.type === "ExpressionStatement") {
    const expr = body[0].expression;
    if (expr?.type === "Literal" && typeof expr.value === "string") return expr.value;
  }
  return undefined;
}

function hastNode(
  type: string,
  hName: string,
  hProperties: Record<string, unknown>,
  children: TreeNode[],
  position?: Position,
): TreeNode {
  return { type, children, position, data: { hName, hProperties } };
}

function oneLine(value: string): string { return value.replace(/\s+/gu, " ").trim(); }
function truncate(value: string, limit: number): string {
  return value.length <= limit ? value : `${value.slice(0, Math.max(0, limit - 1))}…`;
}

export function mdxErrorDetails(error: unknown): MdxErrorDetails {
  const c = error as { line?: unknown; reason?: unknown; message?: unknown; place?: unknown; position?: unknown };
  const message = typeof c.reason === "string" ? c.reason : typeof c.message === "string" ? c.message : String(error);
  const line = finiteNum(c.line) ?? lineFromPlace(c.place) ?? lineFromPlace(c.position) ?? lineFromMessage(message);
  return { line, message };
}

function lineFromPlace(place: unknown): number | undefined {
  if (!place || typeof place !== "object") return undefined;
  const p = place as { line?: unknown; start?: { line?: unknown } };
  return finiteNum(p.line) ?? finiteNum(p.start?.line);
}

function finiteNum(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function lineFromMessage(message: string): number | undefined {
  const m = /\((\d+):\d+(?:-\d+:\d+)?\)/u.exec(message);
  return m ? Number.parseInt(m[1]!, 10) : undefined;
}

export function escapeHtml(value: string): string {
  return value.replace(/[&<>"']/gu, (ch) =>
    ch === "&" ? "&amp;" : ch === "<" ? "&lt;" : ch === ">" ? "&gt;" : ch === '"' ? "&quot;" : "&#x27;",
  );
}
