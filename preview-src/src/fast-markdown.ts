import type { PreviewFileKind } from "./bridge";
import {
  escapeCode,
  type InlineContext,
  type InlinePart,
  renderInline,
  trimBlankEnd,
  trimBlanks,
} from "./fast-markdown-inline";
import { headingSlug } from "./headings";
import type { PreviewLineBreaks } from "./line-breaks";
import { MathFragmentTable, type MathRenderCache } from "./math";
import type { RenderedSegment } from "./segment-assembly";

type Align = "" | "left" | "right" | "center";

/** Fail-closed single-pass CommonMark+GFM+Math fast path (~30x-100x faster than micromark). MDX
 * segments take it when they have no JSX, expression or ESM. */
export function tryFastMarkdownSegment(
  text: string,
  lineBreaks: PreviewLineBreaks,
  mathCache?: MathRenderCache,
  fileKind: PreviewFileKind = "md",
): RenderedSegment | undefined {
  if (
    !text.length ||
    text.includes("\r") ||
    text.charCodeAt(0) === 0xfeff ||
    text.startsWith("---") ||
    text.includes("]:") ||
    text.includes("\u0000")
  )
    return undefined;
  const lines = text.split("\n"),
    pieces: string[] = [""],
    headingSlugs: string[] = [],
    mathTable = new MathFragmentTable(mathCache);
  let mathCount = 0,
    mermaidCount = 0,
    blockCount = 0;

  const push = (s: string): void => {
    pieces[pieces.length - 1] += s;
  };
  const hole = (kind: "L" | "M" | "H", val: number): void => {
    pieces.push(kind, String(val), "");
  };
  const sep = (): void => {
    if (blockCount++ > 0) push("\n");
  };
  const nextMath = (): number => mathCount++,
    context: InlineContext = { mathTable, nextMath, mdx: fileKind === "mdx" };
  const lineAttr = (open: string, line: number, close = '">'): void => {
    push(open);
    hole("L", line);
    push(close);
  };
  const findClose = (from: number, re: RegExp): number => {
    let j = from;
    while (j < lines.length && !re.test(lines[j]!)) j += 1;
    return j;
  };
  const emitMath = (body: string, startLine: number, endLine: number): void => {
    push('<div class="plainsong-math-block" data-math-index="');
    hole("M", nextMath());
    lineAttr('" data-line="', startLine, '" data-line-end="');
    hole("L", endLine);
    push(`"><span data-plainsong-math-slot="${mathTable.add(body, true)}"></span></div>`);
  };
  const parseCells = (raw: string[], line: number): InlinePart[][] | undefined => {
    const out: InlinePart[][] = [];
    for (const c of raw) {
      const r = renderInline(c, line, context);
      if (!r) return undefined;
      out.push(r.parts);
    }
    return out;
  };
  const emitCells = (tag: "th" | "td", line: number, cells: InlinePart[][], aligns: Align[]): void => {
    lineAttr('<tr data-line="', line, '">\n');
    for (let k = 0; k < cells.length; k += 1) {
      lineAttr(aligns[k] ? `<${tag} align="${aligns[k]}" data-line="` : `<${tag} data-line="`, line);
      appendInline(cells[k]!, pieces);
      push(`</${tag}>\n`);
    }
    push("</tr>\n");
  };

  for (let i = 0, n = lines.length; i < n;) {
    const line = lines[i]!;
    if (isBlank(line)) {
      i += 1;
      continue;
    }
    const startLine = i + 1,
      c0 = line.charCodeAt(0);
    if (c0 === 0x20 || c0 === 0x09) return undefined;

    if (line.startsWith("```") && !line.startsWith("````")) {
      const info = trimBlanks(line.slice(3)),
        lang = info.split(/[ \t]/, 1)[0] ?? "";
      // MDX's sanitizer drops a class with a plus sign.
      const plainLang = context.mdx ? /^[A-Za-z0-9_-]*$/ : /^[A-Za-z0-9_+-]*$/;
      if (info.includes("`") || !plainLang.test(lang)) return undefined;
      const j = findClose(i + 1, context.mdx ? /^[ \t]*`{3,}[ \t]*$/ : /^ {0,3}`{3,}[ \t]*$/);
      if (j >= n) return undefined;
      let body = lines.slice(i + 1, j).join("\n");
      if (body) body += "\n";
      sep();
      if (lang === "math") emitMath(body, startLine, j + 1);
      else {
        if (lang === "mermaid") mermaidCount += 1;
        lineAttr('<pre data-line="', startLine, lang ? `"><code class="language-${lang}">` : '"><code>');
        push(`${escapeCode(body)}</code></pre>`);
      }
      i = j + 1;
      continue;
    }

    if (/^\$\$[ \t]*$/.test(line)) {
      const j = findClose(i + 1, context.mdx ? /^[ \t]*\${2,}[ \t]*$/ : /^ {0,3}\${2,}[ \t]*$/);
      if (j >= n) return undefined;
      sep();
      emitMath(lines.slice(i + 1, j).join("\n"), startLine, j + 1);
      i = j + 1;
      continue;
    }

    if (c0 === 0x23) {
      const m = /^(#{1,6})[ \t]+([^ \t].*)$/.exec(line),
        title = m ? trimBlankEnd(m[2]!) : "",
        r = m && !title.endsWith("#") ? renderInline(title, startLine, context) : undefined;
      if (!m || !r) return undefined;
      const level = m[1]!.length,
        slugIdx = headingSlugs.length;
      headingSlugs.push(headingSlug(r.plain) || "section");
      sep();
      push(`<h${level} id="`);
      hole("H", slugIdx);
      lineAttr('" data-line="', startLine);
      appendInline(r.parts, pieces);
      push(`</h${level}>`);
      i += 1;
      continue;
    }

    if (c0 === 0x3e) {
      const q: string[] = [];
      let j = i;
      while (j < n && lines[j]!.startsWith("> ")) {
        const inner = lines[j]!.slice(2);
        if (!inner || startsBlock(inner)) return undefined;
        q.push(inner);
        j += 1;
      }
      const parts =
        q.length && (j >= n || isBlank(lines[j]!))
          ? renderLines(q, startLine, lineBreaks, context)
          : undefined;
      if (!parts) return undefined;
      sep();
      lineAttr('<blockquote data-line="', startLine, '">\n<p data-line="');
      hole("L", startLine);
      push('">');
      appendInline(parts, pieces);
      push("</p>\n</blockquote>");
      i = j;
      continue;
    }

    if (line.startsWith("- ")) {
      const items: Array<{ line: number; task?: boolean; parts: InlinePart[] }> = [];
      let hasTask = false,
        j = i;
      while (j < n && lines[j]!.startsWith("- ")) {
        const rest = lines[j]!.slice(2);
        if (!rest || startsBlock(rest)) return undefined;
        let task: boolean | undefined,
          body = rest;
        if (rest.startsWith("[ ] ") || rest.startsWith("[x] ") || rest.startsWith("[X] ")) {
          hasTask = true;
          task = rest.charCodeAt(1) !== 0x20;
          body = rest.slice(4);
        } else if (rest.startsWith("[")) return undefined;
        const r = isBlank(body) ? undefined : renderInline(trimBlankEnd(body), j + 1, context);
        if (!r) return undefined;
        items.push({ line: j + 1, task, parts: r.parts });
        j += 1;
      }
      if (j < n && !isBlank(lines[j]!)) return undefined;
      // An item after a blank line belongs to the same list and makes it loose.
      if (lines[findClose(j, /[^ \t]/)]?.startsWith("- ")) return undefined;
      sep();
      lineAttr(hasTask ? '<ul class="contains-task-list" data-line="' : '<ul data-line="', startLine, '">\n');
      for (const item of items) {
        if (item.task !== undefined)
          lineAttr(
            '<li class="task-list-item" data-line="',
            item.line,
            item.task
              ? '"><input type="checkbox" checked data-task-checkbox="true"> '
              : '"><input type="checkbox" data-task-checkbox="true"> ',
          );
        else lineAttr('<li data-line="', item.line);
        appendInline(item.parts, pieces);
        push("</li>\n");
      }
      push("</ul>");
      i = j;
      continue;
    }

    if (c0 === 0x7c && i + 1 < n && lines[i + 1]!.startsWith("|")) {
      const header = splitRow(line),
        aligns = parseAligns(lines[i + 1]!);
      const headCells =
        header && aligns && header.length === aligns.length ? parseCells(header, startLine) : undefined;
      if (!header || !aligns || !headCells) return undefined;
      const bodyR: Array<{ line: number; cells: InlinePart[][] }> = [];
      let j = i + 2;
      while (j < n && !isBlank(lines[j]!)) {
        const raw = splitRow(lines[j]!),
          cells = raw && raw.length === header.length ? parseCells(raw, j + 1) : undefined;
        if (!cells) return undefined;
        bodyR.push({ line: j + 1, cells });
        j += 1;
      }
      sep();
      lineAttr('<table data-line="', startLine, '">\n<thead data-line="');
      hole("L", startLine);
      push('">\n');
      emitCells("th", startLine, headCells, aligns);
      push("</thead>");
      if (bodyR.length) {
        lineAttr('\n<tbody data-line="', bodyR[0]!.line, '">\n');
        for (const row of bodyR) emitCells("td", row.line, row.cells, aligns);
        push("</tbody>");
      }
      push("\n</table>");
      i = j;
      continue;
    }

    if (/^[~*+\-=<]/.test(line) || orderedMarker.test(line)) return undefined;
    if (context.mdx && /^(?:import|export)\b/.test(line)) return undefined;
    const pLines: string[] = [];
    let j = i;
    while (j < n && !isBlank(lines[j]!)) {
      const l = lines[j]!;
      if (j > i && startsBlock(l)) return undefined;
      pLines.push(l);
      j += 1;
    }
    const parts = renderLines(pLines, startLine, lineBreaks, context);
    if (!parts) return undefined;
    sep();
    lineAttr('<p data-line="', startLine);
    appendInline(parts, pieces);
    push("</p>");
    i = j;
  }

  return {
    pieces,
    hasBlocks: blockCount > 0,
    rootNodeCount: blockCount === 0 ? 0 : blockCount * 2 - 1,
    headingSlugs,
    mathCount,
    mathHTML: mathTable.html,
    mermaidCount,
    hasEsm: false,
    importsBindings: false,
  };
}

function appendInline(parts: InlinePart[], pieces: string[]): void {
  for (const p of parts) {
    if (typeof p === "string") pieces[pieces.length - 1] += p;
    else pieces.push(p.hole, String(p.value), "");
  }
}

function renderLines(
  lines: string[],
  startLine: number,
  lineBreaks: PreviewLineBreaks,
  context: InlineContext,
): InlinePart[] | undefined {
  const out: InlinePart[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const r = hardBreak.test(lines[i]!)
      ? undefined
      : renderInline(trimBlanks(lines[i]!), startLine + i, context);
    if (!r) return undefined;
    if (i > 0) out.push(lineBreaks === "preserve" ? "<br>\n" : "\n");
    out.push(...r.parts);
  }
  return out;
}

const hardBreak = / {2}$/;
const orderedMarker = /^\d{1,9}[.)](?:[ \t]|$)/;
/** Whether `line`, inside a paragraph, quote or list item, may start another block or be a table's delimiter row. */
const startsBlock = (line: string): boolean => /^[=+\-*#>`~|: \t]/.test(line) || orderedMarker.test(line);
const splitRow = (line: string): string[] | undefined => {
  const cells = /^\|(.*)\|[ \t]*$/.exec(line)?.[1];
  return cells === undefined || cells.includes("\\") ? undefined : cells.split("|").map(trimBlanks);
};

function parseAligns(line: string): Align[] | undefined {
  const cells = splitRow(line);
  if (!cells?.length) return undefined;
  const out: Align[] = [];
  for (const c of cells) {
    if (!/^:?-+:?$/.test(c)) return undefined;
    out.push(
      c.startsWith(":") && c.endsWith(":")
        ? "center"
        : c.endsWith(":")
          ? "right"
          : c.startsWith(":")
            ? "left"
            : "",
    );
  }
  return out;
}

function isBlank(line: string): boolean {
  for (let i = 0; i < line.length; i += 1) {
    const c = line.charCodeAt(i);
    if (c !== 0x20 && c !== 0x09) return false;
  }
  return true;
}
