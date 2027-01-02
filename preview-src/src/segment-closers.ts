/** How an open construct ends. */
export type SegmentCloser =
  /** Fenced code or `$$` math: a line of at least `size` markers after up to three spaces. */
  | { kind: "fence"; marker: "`" | "~" | "$"; size: number }
  /** An HTML block of kinds 1-5: the first line that contains `end`. */
  | { kind: "html"; end: RegExp }
  /** An MDX JSX element: the first line with its closing tag. */
  | { kind: "jsx"; name: string };

/** How the top-level mdast node of `type` whose opening line starts at `offset` in `source`
 * ends, when it is a construct that can swallow the sentinel. */
export function closerForOpenNode(
  type: string,
  source: string,
  offset: number | undefined,
): SegmentCloser | undefined {
  if (offset === undefined) return undefined;
  const lineEnd = source.indexOf("\n", offset),
    line = source.slice(offset, lineEnd === -1 ? source.length : lineEnd).trimStart();
  if (type === "code" || type === "math") {
    const fence = /^(?:`{3,}|~{3,}|\${2,})/u.exec(line)?.[0];
    return fence ? { kind: "fence", marker: fence[0] as "`" | "~" | "$", size: fence.length } : undefined;
  }
  if (type !== "html") return undefined;
  const end = /^<(?:pre|script|style|textarea)(?:[\s>]|$)/iu.test(line)
    ? /<\/(?:pre|script|style|textarea)>/iu
    : line.startsWith("<!--")
      ? /--!?>/u
      : line.startsWith("<?")
        ? /\?>/u
        : line.startsWith("<![CDATA[")
          ? /\]\]>/u
          : /^<![A-Za-z]/u.test(line)
            ? />/u
            : undefined;
  return end ? { kind: "html", end } : undefined;
}

/** The element an MDX "Expected a closing tag for `<Name>`" error is about. */
export function closerForUnclosedJsx(error: unknown): SegmentCloser | undefined {
  if (!(error instanceof Error) || (error as { ruleId?: unknown }).ruleId !== "end-tag-mismatch")
    return undefined;
  const name = /^Expected a closing tag for `<([^`>\s]*)/u.exec(error.message)?.[1];
  return name === undefined ? undefined : { kind: "jsx", name };
}

/** Offset of the line after the one that closes the construct, searching from `from` (a line
 * start), or undefined when nothing before the end of `text` closes it. */
export function closeOffset(text: string, from: number, closer: SegmentCloser): number | undefined {
  const esc = (v: string) => v.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&");
  const pattern =
    closer.kind === "fence"
      ? new RegExp(`^ {0,3}${esc(closer.marker)}{${closer.size},}[ \\t]*$`, "gmu")
      : closer.kind === "html"
        ? new RegExp(closer.end.source, `${closer.end.flags}g`)
        : new RegExp(`</${esc(closer.name)}(?=[\\s/>]|$)`, "gmu");
  pattern.lastIndex = from;
  const match = pattern.exec(text);
  if (match === null) return undefined;
  const nl = text.indexOf("\n", match.index);
  return nl === -1 ? text.length : nl + 1;
}
