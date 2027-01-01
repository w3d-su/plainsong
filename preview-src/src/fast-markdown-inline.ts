import type { MathFragmentTable } from "./math";

export type InlinePart = string | { hole: "L" | "M"; value: number };

/** What a render needs while it reads inline text. */
export interface InlineContext {
  mathTable: MathFragmentTable;
  nextMath: () => number;
  /** MDX reads `{` in prose as an expression, has no indented code (so a closing fence may stand
   * at any indentation), and its sanitizer drops some classes and URL schemes. */
  mdx: boolean;
}

const unsafeMarkdownProse = /[\\<&~_]/,
  unsafeMdxProse = /[\\<&~_{]/,
  autolinkHint = /(?:https?:\/\/|www\.|mailto:|@)/i;
const blankEdge = /^[ \t]|[ \t]$/;
// Next to these, CommonMark's flanking rules decide whether a `*` run is emphasis.
const unsafeEmphasisEdge = /^[\p{P}\p{S}\s]|[\p{P}\p{S}\s]$/u;

// The lookbehind keeps a long run of blanks inside a line from being tried at every start.
export const trimBlankEnd = (text: string): string => text.replace(/(?<![ \t])[ \t]+$/, "");
export const trimBlanks = (text: string): string => trimBlankEnd(text.replace(/^[ \t]+/, ""));
export const escapeCode = (v: string): string => v.replace(/[&<]/g, (c) => (c === "&" ? "&#x26;" : "&#x3C;"));

export function renderInline(
  text: string,
  line: number,
  { mathTable, nextMath, mdx }: InlineContext,
): { parts: InlinePart[]; plain: string } | undefined {
  const parts: InlinePart[] = [],
    unsafeProse = mdx ? unsafeMdxProse : unsafeMarkdownProse,
    len = text.length;
  let plain = "",
    pos = 0,
    run = 0;
  const flush = (end: number): boolean => {
    if (end <= run) return true;
    const s = text.slice(run, end);
    if (unsafeProse.test(s) || autolinkHint.test(s)) return false;
    parts.push(s);
    plain += s;
    return true;
  };
  while (pos < len) {
    const ch = text.charCodeAt(pos);
    if (ch === 0x60) {
      if (text.charCodeAt(pos + 1) === 0x60) return undefined;
      const close = text.indexOf("`", pos + 1),
        body = close === -1 ? "" : text.slice(pos + 1, close);
      if (close === -1 || !body || text.charCodeAt(close + 1) === 0x60 || blankEdge.test(body) || !flush(pos))
        return undefined;
      parts.push(`<code>${escapeCode(body)}</code>`);
      plain += body;
      pos = run = close + 1;
    } else if (ch === 0x24) {
      if (text.charCodeAt(pos + 1) === 0x24) return undefined;
      const close = text.indexOf("$", pos + 1),
        body = close > pos + 1 ? text.slice(pos + 1, close) : "";
      if (
        close <= pos + 1 ||
        text.charCodeAt(close + 1) === 0x24 ||
        blankEdge.test(body) ||
        body.endsWith("\\") ||
        !flush(pos)
      )
        return undefined;
      parts.push(
        '<span class="plainsong-math-inline" data-math-index="',
        { hole: "M", value: nextMath() },
        '" data-line="',
        { hole: "L", value: line },
        `"><span data-plainsong-math-slot="${mathTable.add(body, false)}"></span></span>`,
      );
      plain += body;
      pos = run = close + 1;
    } else if (ch === 0x2a) {
      const bold = text.charCodeAt(pos + 1) === 0x2a,
        d = bold ? "**" : "*",
        s = pos + d.length;
      if (bold && text.charCodeAt(pos + 2) === 0x2a) return undefined;
      const close = text.indexOf(d, s),
        body = close > s ? text.slice(s, close) : "";
      if (
        close <= s ||
        text.charCodeAt(close + d.length) === 0x2a ||
        unsafeEmphasisEdge.test(body) ||
        /[*`[\]$!]/.test(body) ||
        unsafeProse.test(body) ||
        autolinkHint.test(body) ||
        !flush(pos)
      )
        return undefined;
      parts.push(bold ? `<strong>${body}</strong>` : `<em>${body}</em>`);
      plain += body;
      pos = run = close + d.length;
    } else if (ch === 0x5b || (ch === 0x21 && text.charCodeAt(pos + 1) === 0x5b)) {
      const isImg = ch === 0x21,
        cb = text.indexOf("]", pos + (isImg ? 2 : 1));
      if (cb === -1 || text.charCodeAt(cb + 1) !== 0x28) return undefined;
      const label = text.slice(pos + (isImg ? 2 : 1), cb),
        cp = text.indexOf(")", cb + 2);
      if (
        cp === -1 ||
        blankEdge.test(label) ||
        /[[*`!$"']/.test(label) ||
        unsafeProse.test(label) ||
        autolinkHint.test(label)
      )
        return undefined;
      const url = text.slice(cb + 2, cp);
      // `;` may end an entity, and remark percent-encodes brackets.
      if (!/^[A-Za-z0-9._~:/?#@!$&*+,=-]+$/.test(url) || !flush(pos)) return undefined;
      if (mdx && /^[^/?#]*:/.test(url) && !/^https?:/.test(url)) return undefined;
      if (isImg) parts.push(`<img src="${escapeCode(url)}" alt="${label}">`);
      else {
        parts.push(`<a href="${escapeCode(url)}">${label}</a>`);
        plain += label;
      }
      pos = run = cp + 1;
    } else pos += 1;
  }
  return flush(len) ? { parts, plain } : undefined;
}
