import type { PreviewLineBreaks } from "./bridge";
import { MathFragmentTable, type MathRenderCache } from "./math";
import { headingSlug, type RenderedSegment } from "./pipeline";

type InlinePart = string | { hole: "L" | "M"; value: number };
type Align = "" | "left" | "right" | "center";

/** Fail-closed single-pass CommonMark+GFM+Math fast-path for `.md` segments (~30x-100x faster than micromark). */
export function tryFastMarkdownSegment(text: string, lineBreaks: PreviewLineBreaks, mathCache?: MathRenderCache): RenderedSegment | undefined {
  if (!text.length || text.includes("\r") || text.charCodeAt(0) === 0xfeff || text.startsWith("---") || text.includes("]:")) return undefined;
  const lines = text.split("\n"), pieces: string[] = [""], headingSlugs: string[] = [], mathTable = new MathFragmentTable(mathCache);
  let mathCount = 0, hasMermaid = false, blockCount = 0;

  const push = (s: string): void => { pieces[pieces.length - 1] += s; };
  const hole = (kind: "L" | "M" | "H", val: number): void => { pieces.push(kind, String(val), ""); };
  const sep = (): void => { if (blockCount++ > 0) push("\n"); };
  const nextMath = (): number => mathCount++;
  const lineAttr = (open: string, line: number, close = '">'): void => { push(open); hole("L", line); push(close); };
  const findClose = (from: number, re: RegExp): number => { let j = from; while (j < lines.length && !re.test(lines[j]!)) j += 1; return j; };
  const emitMath = (body: string, startLine: number, endLine: number): void => {
    push('<div class="plainsong-math-block" data-math-index="'); hole("M", nextMath());
    lineAttr('" data-line="', startLine, '" data-line-end="'); hole("L", endLine);
    push(`"><span data-plainsong-math-slot="${mathTable.add(body, true)}"></span></div>`);
  };
  const parseCells = (raw: string[], line: number): InlinePart[][] | undefined => {
    const out: InlinePart[][] = [];
    for (const c of raw) { const r = renderInline(c, line, mathTable, nextMath); if (!r) return undefined; out.push(r.parts); }
    return out;
  };
  const emitCells = (tag: "th" | "td", line: number, cells: InlinePart[][], aligns: Align[]): void => {
    lineAttr('<tr data-line="', line, '">\n');
    for (let k = 0; k < cells.length; k += 1) {
      lineAttr(aligns[k] ? `<${tag} align="${aligns[k]}" data-line="` : `<${tag} data-line="`, line);
      appendInline(cells[k]!, pieces); push(`</${tag}>\n`);
    }
    push("</tr>\n");
  };

  for (let i = 0, n = lines.length; i < n;) {
    const line = lines[i]!;
    if (isBlank(line)) { i += 1; continue; }
    const startLine = i + 1, c0 = line.charCodeAt(0);
    if (c0 === 0x20 || c0 === 0x09) return undefined;

    if (line.startsWith("```") && !line.startsWith("````")) {
      const info = line.slice(3).trim(), lang = info.split(/[ \t]/, 1)[0] ?? "";
      if (info.includes("`") || (lang && !/^[A-Za-z0-9_+-]+$/.test(lang))) return undefined;
      const j = findClose(i + 1, /^```[ \t]*$/);
      if (j >= n) return undefined;
      const body = j > i + 1 ? lines.slice(i + 1, j).join("\n") : "";
      sep();
      if (lang === "math") emitMath(body, startLine, j + 1);
      else {
        if (lang === "mermaid") hasMermaid = true;
        lineAttr('<pre data-line="', startLine, lang ? `"><code class="language-${lang}">` : '"><code>');
        if (body.length) push(escapeCode(body) + "\n");
        push("</code></pre>");
      }
      i = j + 1; continue;
    }

    if (/^\$\$[ \t]*$/.test(line)) {
      const j = findClose(i + 1, /^\$\$[ \t]*$/);
      if (j >= n) return undefined;
      sep(); emitMath(lines.slice(i + 1, j).join("\n"), startLine, j + 1); i = j + 1; continue;
    }

    if (c0 === 0x23) {
      const m = /^(#{1,6})[ \t]+(.+?)[ \t]*$/.exec(line), r = m && !m[2]!.endsWith("#") ? renderInline(m[2]!, startLine, mathTable, nextMath) : undefined;
      if (!m || !r) return undefined;
      const level = m[1]!.length, slugIdx = headingSlugs.length;
      headingSlugs.push(headingSlug(r.plain) || "section");
      sep(); push(`<h${level} id="`); hole("H", slugIdx); lineAttr('" data-line="', startLine);
      appendInline(r.parts, pieces); push(`</h${level}>`); i += 1; continue;
    }

    if (c0 === 0x3e) {
      const q: string[] = []; let j = i;
      while (j < n && lines[j]!.startsWith("> ")) {
        const inner = lines[j]!.slice(2);
        if (!inner || /^[>#*+\-`~| \t0-9]/.test(inner) || /  $/.test(inner)) return undefined;
        q.push(inner); j += 1;
      }
      const parts = q.length && (j >= n || isBlank(lines[j]!)) ? renderLines(q, startLine, lineBreaks, mathTable, nextMath) : undefined;
      if (!parts) return undefined;
      sep(); lineAttr('<blockquote data-line="', startLine, '">\n<p data-line="'); hole("L", startLine); push('">');
      appendInline(parts, pieces); push("</p>\n</blockquote>"); i = j; continue;
    }

    if (line.startsWith("- ")) {
      const items: Array<{ line: number; task?: boolean; parts: InlinePart[] }> = []; let hasTask = false, j = i;
      while (j < n && lines[j]!.startsWith("- ")) {
        const rest = lines[j]!.slice(2);
        if (!rest || /^[>#*+\-`~| \t]/.test(rest)) return undefined;
        let task: boolean | undefined, body = rest;
        if (rest.startsWith("[ ] ") || rest.startsWith("[x] ") || rest.startsWith("[X] ")) { hasTask = true; task = rest.charCodeAt(1) !== 0x20; body = rest.slice(4); }
        else if (rest.startsWith("[")) return undefined;
        const r = renderInline(body, j + 1, mathTable, nextMath);
        if (!r) return undefined;
        items.push({ line: j + 1, task, parts: r.parts }); j += 1;
      }
      if (j < n && !isBlank(lines[j]!)) return undefined;
      sep(); lineAttr(hasTask ? '<ul class="contains-task-list" data-line="' : '<ul data-line="', startLine, '">\n');
      for (const item of items) {
        if (item.task !== undefined) lineAttr('<li class="task-list-item" data-line="', item.line, item.task ? '"><input type="checkbox" checked data-task-checkbox="true"> ' : '"><input type="checkbox" data-task-checkbox="true"> ');
        else lineAttr('<li data-line="', item.line);
        appendInline(item.parts, pieces); push("</li>\n");
      }
      push("</ul>"); i = j; continue;
    }

    if (c0 === 0x7c && i + 1 < n && lines[i + 1]!.startsWith("|")) {
      const header = splitRow(line), aligns = parseAligns(lines[i + 1]!);
      const headCells = header && aligns && header.length === aligns.length ? parseCells(header, startLine) : undefined;
      if (!header || !aligns || !headCells) return undefined;
      const bodyR: Array<{ line: number; cells: InlinePart[][] }> = []; let j = i + 2;
      while (j < n && !isBlank(lines[j]!)) {
        const raw = splitRow(lines[j]!), cells = raw && raw.length === header.length ? parseCells(raw, j + 1) : undefined;
        if (!cells) return undefined;
        bodyR.push({ line: j + 1, cells }); j += 1;
      }
      sep(); lineAttr('<table data-line="', startLine, '">\n<thead data-line="'); hole("L", startLine); push('">\n');
      emitCells("th", startLine, headCells, aligns); push("</thead>");
      if (bodyR.length) { lineAttr('\n<tbody data-line="', bodyR[0]!.line, '">\n'); for (const row of bodyR) emitCells("td", row.line, row.cells, aligns); push("</tbody>"); }
      push("\n</table>"); i = j; continue;
    }

    if (/^[~*+\-=<]|^\d{1,9}[.)][ \t]/.test(line)) return undefined;
    const pLines: string[] = []; let j = i;
    while (j < n && !isBlank(lines[j]!)) {
      const l = lines[j]!;
      if ((j > i && /^[=+\-*#>`~|$ \t]|^\d{1,9}[.)][ \t]/.test(l)) || /[ \t]{2,}$/.test(l)) return undefined;
      pLines.push(l); j += 1;
    }
    const parts = renderLines(pLines, startLine, lineBreaks, mathTable, nextMath);
    if (!parts) return undefined;
    sep(); lineAttr('<p data-line="', startLine); appendInline(parts, pieces); push("</p>"); i = j;
  }

  return {
    pieces, hasBlocks: blockCount > 0, rootNodeCount: blockCount === 0 ? 0 : blockCount * 2 - 1,
    headingSlugs, mathCount, mathHTML: mathTable.html, hasMermaid, hasEsm: false, importsBindings: false,
  };
}

function appendInline(parts: InlinePart[], pieces: string[]): void {
  for (const p of parts) { if (typeof p === "string") pieces[pieces.length - 1] += p; else pieces.push(p.hole, String(p.value), ""); }
}

function renderLines(lines: string[], startLine: number, lineBreaks: PreviewLineBreaks, mathTable: MathFragmentTable, nextMath: () => number): InlinePart[] | undefined {
  const out: InlinePart[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const r = renderInline(lines[i]!.replace(/^[ \t]+|[ \t]+$/g, ""), startLine + i, mathTable, nextMath);
    if (!r) return undefined;
    if (i > 0) out.push(lineBreaks === "preserve" ? "<br>\n" : "\n");
    out.push(...r.parts);
  }
  return out;
}

const unsafeProse = /[\\<&~_\u0000]/, autolinkHint = /(?:https?:\/\/|www\.|mailto:|@)/i;

function renderInline(text: string, line: number, mathTable: MathFragmentTable, nextMath: () => number): { parts: InlinePart[]; plain: string } | undefined {
  const parts: InlinePart[] = [], len = text.length;
  let plain = "", pos = 0, run = 0;
  const flush = (end: number): boolean => {
    if (end <= run) return true;
    const s = text.slice(run, end);
    if (unsafeProse.test(s) || autolinkHint.test(s)) return false;
    parts.push(s); plain += s; return true;
  };
  while (pos < len) {
    const ch = text.charCodeAt(pos);
    if (ch === 0x60) {
      if (text.charCodeAt(pos + 1) === 0x60) return undefined;
      const close = text.indexOf("`", pos + 1), body = close === -1 ? "" : text.slice(pos + 1, close);
      if (close === -1 || !body || body.includes("\u0000") || (body.startsWith(" ") && body.endsWith(" ")) || !flush(pos)) return undefined;
      parts.push(`<code>${escapeCode(body)}</code>`); plain += body; pos = run = close + 1;
    } else if (ch === 0x24) {
      if (text.charCodeAt(pos + 1) === 0x24) return undefined;
      const close = text.indexOf("$", pos + 1), body = close > pos + 1 ? text.slice(pos + 1, close) : "";
      if (close <= pos + 1 || body.startsWith(" ") || body.endsWith(" ") || body.includes("$") || body.includes("\u0000") || body.endsWith("\\") || body.includes("\\$") || !flush(pos)) return undefined;
      parts.push('<span class="plainsong-math-inline" data-math-index="', { hole: "M", value: nextMath() },
        '" data-line="', { hole: "L", value: line }, `"><span data-plainsong-math-slot="${mathTable.add(body, false)}"></span></span>`);
      plain += body; pos = run = close + 1;
    } else if (ch === 0x2a) {
      const bold = text.charCodeAt(pos + 1) === 0x2a, d = bold ? "**" : "*", s = pos + d.length;
      if ((bold && text.charCodeAt(pos + 2) === 0x2a) || s >= len || text.charCodeAt(s) === 0x20) return undefined;
      const close = text.indexOf(d, s), body = close > s ? text.slice(s, close) : "";
      if (close <= s || text.charCodeAt(close - 1) === 0x20 || /[*`[\]$!]/.test(body) || unsafeProse.test(body) || autolinkHint.test(body) || !flush(pos)) return undefined;
      parts.push(bold ? `<strong>${body}</strong>` : `<em>${body}</em>`); plain += body; pos = run = close + d.length;
    } else if (ch === 0x5b || (ch === 0x21 && text.charCodeAt(pos + 1) === 0x5b)) {
      const isImg = ch === 0x21, cb = text.indexOf("]", pos + (isImg ? 2 : 1));
      if (cb === -1 || text.charCodeAt(cb + 1) !== 0x28) return undefined;
      const label = text.slice(pos + (isImg ? 2 : 1), cb), cp = text.indexOf(")", cb + 2);
      if (cp === -1 || /[[*`!$"]/.test(label) || unsafeProse.test(label) || autolinkHint.test(label)) return undefined;
      const url = text.slice(cb + 2, cp);
      if (!/^[A-Za-z0-9._~:/?#[\]@!$&'*+,;=-]+$/.test(url) || !flush(pos)) return undefined;
      if (isImg) parts.push(`<img src="${url}" alt="${label}">`); else { parts.push(`<a href="${url}">${label}</a>`); plain += label; }
      pos = run = cp + 1;
    } else pos += 1;
  }
  return flush(len) ? { parts, plain } : undefined;
}

const splitRow = (line: string): string[] | undefined => {
  const t = line.trim();
  return !t.startsWith("|") || !t.endsWith("|") || t.includes("\\") ? undefined : t.slice(1, -1).split("|").map((c) => c.trim());
};

function parseAligns(line: string): Align[] | undefined {
  const cells = splitRow(line);
  if (!cells?.length) return undefined;
  const out: Align[] = [];
  for (const c of cells) {
    if (!/^:?-+:?$/.test(c)) return undefined;
    out.push(c.startsWith(":") && c.endsWith(":") ? "center" : c.endsWith(":") ? "right" : c.startsWith(":") ? "left" : "");
  }
  return out;
}

const escapeCode = (v: string): string => v.replace(/[&<]/g, (c) => (c === "&" ? "&#x26;" : "&#x3C;"));
function isBlank(line: string): boolean {
  for (let i = 0; i < line.length; i += 1) { const c = line.charCodeAt(i); if (c !== 0x20 && c !== 0x09) return false; }
  return true;
}
