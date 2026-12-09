import type { TreeNode } from "./mdx-placeholders";

/**
 * How a single line ending inside a paragraph shows (`project-reference.md` §7.2, §11).
 * `standard` follows CommonMark: a soft line break, shown as a space. `preserve` shows it as
 * a line break. Only the preview and its exports change; the Markdown source never does.
 */
export type PreviewLineBreaks = "standard" | "preserve";

/** Anything other than `preserve`, including a missing field, is the standard behavior. */
export function previewLineBreaks(value: unknown): PreviewLineBreaks {
  return value === "preserve" ? "preserve" : "standard";
}

const lineEnding = /\r\n|\r|\n/;

/**
 * With `preserve`, turns every line ending left in a text node into a hard break.
 *
 * In mdast only a soft line break leaves a line ending in a `text` node: the parser already
 * made `break` nodes of hard breaks and removed the spaces around soft ones. Code, inline
 * code, math, raw HTML, frontmatter and MDX expressions or ESM are not text nodes, so their
 * line endings stay. MDX `<pre>` and `<code>` elements hold text nodes, but they are code
 * too, and a `<pre>` already shows its line endings, so their text is left alone as well.
 * A block never spans two segments, so segment and whole renders agree.
 */
export function remarkLineBreaks(lineBreaks: PreviewLineBreaks) {
  if (lineBreaks !== "preserve") return;
  return (tree: TreeNode) => {
    splitSoftBreaks(tree);
  };
}

function splitSoftBreaks(parent: TreeNode): void {
  const children = parent.children;
  if (!children) return;
  let split: TreeNode[] | undefined;
  children.forEach((child, index) => {
    if (child.type === "text" && child.value !== undefined && lineEnding.test(child.value)) {
      split ??= children.slice(0, index);
      child.value.split(lineEnding).forEach((part, partIndex) => {
        if (partIndex > 0) split!.push({ type: "break" });
        if (part) split!.push({ type: "text", value: part });
      });
      return;
    }
    if (!keepsLineEndings(child)) splitSoftBreaks(child);
    split?.push(child);
  });
  if (split) parent.children = split;
}

const codeElementNames = new Set(["pre", "code"]);

/** An MDX `<pre>` or `<code>` element, which `remarkMdxPlaceholders` renders as itself. */
function keepsLineEndings(node: TreeNode): boolean {
  if (node.type !== "mdxJsxFlowElement" && node.type !== "mdxJsxTextElement") return false;
  const name = (node as { name?: string | null }).name;
  return typeof name === "string" && codeElementNames.has(name);
}
