import type { PreviewLineBreaks } from "./bridge";
import { MathFragmentTable, type MathRenderCache } from "./math";
import { headingSlug, type RenderedSegment } from "./pipeline";

/** Fail-closed single-pass CommonMark+GFM+Math fast-path for `.md` segments (~30x-100x
 * faster than micromark on cold 100 KB–1 MiB docs; returns `undefined` on any complex syntax). */
export function tryFastMarkdownSegment(
  text: string,
  lineBreaks: PreviewLineBreaks,
  mathCache?: MathRenderCache,
): RenderedSegment | undefined {
  if (!text.length || text.includes("\r") || text.charCodeAt(0) === 0xfeff || text.startsWith("---") || text.includes("]:")) {
    return undefined;
  }
  const lines = text.split("\n");
  const pieces: string[] = [""];
  const headingSlugs: string[] = [];
  const mathTable = new MathFragmentTable(mathCache);
  let mathCount = 0;
  let hasMermaid = false;
  let blockCount = 0;
  const push = (s: string): void => { pieces[pieces.length - 1] += s; };
  const hole = (kind: "L" | "M" | "H", val: number): void => { pieces.push(kind, String(val), ""); };
  const sep = (): void => { if (blockCount++ > 0) push("\n"); };
  const nextMath = (): number => mathCount++;

  for (let i = 0, n = lines.length; i < n;) {
    const line = lines[i]!;
    if (isBlank(line)) { i += 1; continue; }
    const startLine = i + 1;
    const c0 = line.charCodeAt(0);
    if (c0 === 0x20 || c0 === 0x09) return undefined;

    // 1. Fenced code block (```lang ... ```)
    if (line.startsWith("```") && !line.startsWith("````")) {
      const info = line.slice(3).trim();
      if (info.includes("`")) return undefined;
      const lang = info.split(/[ \t]/, 1)[0] ?? "";
      if (lang && !/^[A-Za-z0-9_+-]+$/.test(lang)) return undefined;
      let j = i + 1;
      while (j < n && !/^```[ \t]*$/.test(lines[j]!)) j += 1;
      if (j >= n) return undefined;
      const body = j > i + 1 ? lines.slice(i + 1, j).join("\n") : "";
      sep();
      if (lang === "math") {
        pushMathBlock(push, hole, mathTable.add(body, true), nextMath(), startLine, j + 1);
      } else {
        if (lang === "mermaid") hasMermaid = true;
        push('<pre data-line="'); hole("L", startLine);
        push(lang ? `"><code class="language-${lang}">` : '"><code>');
        if (body.length) push(escapeCode(body) + "\n");
        push("</code></pre>");
      }
      i = j + 1; continue;
    }

    // 2. Display math ($$\n...\n$$)
    if (/^\$\$[ \t]*$/.test(line)) {
      let j = i + 1;
      while (j < n && !/^\$\$[ \t]*$/.test(lines[j]!)) j += 1;
      if (j >= n) return undefined;
      sep();
      pushMathBlock(push, hole, mathTable.add(lines.slice(i + 1, j).join("\n"), true), nextMath(), startLine, j + 1);
      i = j + 1; continue;
    }

    // 3. ATX heading
    if (c0 === 0x23) {
      const m = /^(#{1,6})[ \t]+(.+?)[ \t]*$/.exec(line);
      if (!m || m[2]!.endsWith("#")) return undefined;
      const r = renderInline(m[2]!, startLine, mathTable, nextMath);
      if (!r) return undefined;
      const level = m[1]!.length;
      const slugIdx = headingSlugs.length;
      headingSlugs.push(headingSlug(r.plain) || "section");
      sep();
      push(`<h${level} id="`); hole("H", slugIdx); push('" data-line="'); hole("L", startLine); push('">');
      appendInline(r.parts, pieces);
      push(`</h${level}>`);
      i += 1; continue;
    }

    // 4. Single-level blockquote
    if (c0 === 0x3e) {
      const q: string[] = [];
      let j = i;
      while (j < n && lines[j]!.startsWith("> ")) {
        const inner = lines[j]!.slice(2);
        if (!inner || /^[>#*+\-`~| \t0-9]/.test(inner) || /  $/.test(inner)) return undefined;
        q.push(inner); j += 1;
      }
      if (!q.length || (j < n && !isBlank(lines[j]!))) return undefined;
      const parts = renderLines(q, startLine, lineBreaks, mathTable, nextMath);
      if (!parts) return undefined;
      sep();
      push('<blockquote data-line="'); hole("L", startLine); push('">\n<p data-line="'); hole("L", startLine); push('">');
      appendInline(parts, pieces); push("</p>\n</blockquote>");
      i = j; continue;
    }

    // 5. Simple tight unordered / task list
    if (line.startsWith("- ")) {
      const items: Array<{ line: number; task?: boolean; parts: InlinePart[] }> = [];
      let hasTask = false;
      let j = i;
      while (j < n && lines[j]!.startsWith("- ")) {
        const rest = lines[j]!.slice(2);
        if (!rest || /^[>#*+\-`~| \t]/.test(rest)) return undefined;
        let task: boolean | undefined;
        let body = rest;
        if (rest.startsWith("[ ] ") || rest.startsWith("[x] ") || rest.startsWith("[X] ")) {
          hasTask = true; task = rest.charCodeAt(1) !== 0x20; body = rest.slice(4);
        } else if (rest.startsWith("[")) return undefined;
        const r = renderInline(body, j + 1, mathTable, nextMath);
        if (!r) return undefined;
        items.push({ line: j + 1, task, parts: r.parts });
        j += 1;
      }
      if (j < n && !isBlank(lines[j]!)) return undefined;
      sep();
      push(hasTask ? '<ul class="contains-task-list" data-line="' : '<ul data-line="'); hole("L", startLine); push('">\n');
      for (const item of items) {
        if (item.task !== undefined) {
          push('<li class="task-list-item" data-line="'); hole("L", item.line);
          push(item.task ? '"><input type="checkbox" checked data-task-checkbox="true"> ' : '"><input type="checkbox" data-task-checkbox="true"> ');
        } else {
          push('<li data-line="'); hole("L", item.line); push('">');
        }
        appendInline(item.parts, pieces); push("</li>\n");
      }
      push("</ul>");
      i = j; continue;
    }

    // 6. Simple GFM table
    if (c0 === 0x7c && i + 1 < n && lines[i + 1]!.startsWith("|")) {
      const header = splitRow(line);
      const aligns = parseAligns(lines[i + 1]!);
      if (!header || !aligns || header.length !== aligns.length) return undefined;
      const headR = header.map((c) => renderInline(c, startLine, mathTable, nextMath));
      if (headR.some((r) => !r)) return undefined;
      const bodyR: Array<{ line: number; cells: InlinePart[][] }> = [];
      let j = i + 2;
      while (j < n && !isBlank(lines[j]!)) {
        const raw = splitRow(lines[j]!);
        if (!raw || raw.length !== header.length) return undefined;
        const cells: InlinePart[][] = [];
        for (const c of raw) {
          const r = renderInline(c, j + 1, mathTable, nextMath);
          if (!r) return undefined;
          cells.push(r.parts);
        }
        bodyR.push({ line: j + 1, cells });
        j += 1;
      }
      sep();
      push('<table data-line="'); hole("L", startLine);
      push('">\n<thead data-line="'); hole("L", startLine);
      push('">\n<tr data-line="'); hole("L", startLine); push('">\n');
      for (let k = 0; k < headR.length; k += 1) {
        push(aligns[k] ? `<th align="${aligns[k]}" data-line="` : '<th data-line="');
        hole("L", startLine); push('">'); appendInline(headR[k]!.parts, pieces); push("</th>\n");
      }
      push("</tr>\n</thead>");
      if (bodyR.length) {
        push('\n<tbody data-line="'); hole("L", bodyR[0]!.line); push('">\n');
        for (const row of bodyR) {
          push('<tr data-line="'); hole("L", row.line); push('">\n');
          for (let k = 0; k < row.cells.length; k += 1) {
            push(aligns[k] ? `<td align="${aligns[k]}" data-line="` : '<td data-line="');
            hole("L", row.line); push('">'); appendInline(row.cells[k]!, pieces); push("</td>\n");
          }
          push("</tr>\n");
        }
        push("</tbody>");
      }
      push("\n</table>");
      i = j; continue;
    }

    // 7. Plain paragraph
    if (/^[~*+\-=<]|^\d{1,9}[.)][ \t]/.test(line)) return undefined;
    const pLines: string[] = [];
    let j = i;
    while (j < n && !isBlank(lines[j]!)) {
      const l = lines[j]!;
      if ((j > i && /^[=+\-*#>`~|$ \t]|^\d{1,9}[.)][ \t]/.test(l)) || /[ \t]{2,}$/.test(l)) return undefined;
      pLines.push(l); j += 1;
    }
    const parts = renderLines(pLines, startLine, lineBreaks, mathTable, nextMath);
    if (!parts) return undefined;
    sep();
    push('<p data-line="'); hole("L", startLine); push('">');
    appendInline(parts, pieces); push("</p>");
    i = j;
  }

  return {
    pieces, hasBlocks: blockCount > 0, rootNodeCount: blockCount === 0 ? 0 : blockCount * 2 - 1,
    headingSlugs, mathCount, mathHTML: mathTable.html, hasMermaid, hasEsm: false, importsBindings: false,
  };
}

type InlinePart = string | { hole: "L" | "M"; value: number };

function pushMathBlock(
  push: (s: string) => void, hole: (k: "L" | "M" | "H", v: number) => void,
  slot: number, ordinal: number, startLine: number, endLine: number,
): void {
  push('<div class="plainsong-math-block" data-math-index="'); hole("M", ordinal);
  push('" data-line="'); hole("L", startLine); push('" data-line-end="'); hole("L", endLine);
  push(`"><span data-plainsong-math-slot="${slot}"></span></div>`);
}

function appendInline(parts: InlinePart[], pieces: string[]): void {
  for (const p of parts) {
    if (typeof p === "string") pieces[pieces.length - 1] += p;
    else pieces.push(p.hole, String(p.value), "");
  }
}

function renderLines(
  lines: string[], startLine: number, lineBreaks: PreviewLineBreaks, mathTable: MathFragmentTable, nextMath: () => number,
): InlinePart[] | undefined {
  const out: InlinePart[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const r = renderInline(lines[i]!.replace(/^[ \t]+|[ \t]+$/g, ""), startLine + i, mathTable, nextMath);
    if (!r) return undefined;
    if (i > 0) out.push(lineBreaks === "preserve" ? "<br>\n" : "\n");
    for (const p of r.parts) out.push(p);
  }
  return out;
}

const unsafeProse = /[\\<&~_\u0000]/;
const autolinkHint = /(?:https?:\/\/|www\.|mailto:|@)/i;

function renderInline(
  text: string, line: number, mathTable: MathFragmentTable, nextMath: () => number,
): { parts: InlinePart[]; plain: string } | undefined {
  const parts: InlinePart[] = [];
  let plain = "";
  let pos = 0;
  let run = 0;
  const len = text.length;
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
      const close = text.indexOf("`", pos + 1);
      if (close === -1) return undefined;
      const body = text.slice(pos + 1, close);
      if (!body || body.includes("\u0000") || (body.startsWith(" ") && body.endsWith(" "))) return undefined;
      if (!flush(pos)) return undefined;
      parts.push(`<code>${escapeCode(body)}</code>`); plain += body; pos = run = close + 1;
    } else if (ch === 0x24) {
      if (text.charCodeAt(pos + 1) === 0x24) return undefined;
      const close = text.indexOf("$", pos + 1);
      if (close <= pos + 1) return undefined;
      const body = text.slice(pos + 1, close);
      if (body.startsWith(" ") || body.endsWith(" ") || body.includes("$") || body.includes("\u0000") || body.endsWith("\\") || body.includes("\\$")) return undefined;
      if (!flush(pos)) return undefined;
      parts.push(
        '<span class="plainsong-math-inline" data-math-index="', { hole: "M", value: nextMath() },
        '" data-line="', { hole: "L", value: line },
        `"><span data-plainsong-math-slot="${mathTable.add(body, false)}"></span></span>`,
      );
      plain += body; pos = run = close + 1;
    } else if (ch === 0x2a) {
      const bold = text.charCodeAt(pos + 1) === 0x2a;
      if (bold && text.charCodeAt(pos + 2) === 0x2a) return undefined;
      const d = bold ? "**" : "*";
      const s = pos + d.length;
      if (s >= len || text.charCodeAt(s) === 0x20) return undefined;
      const close = text.indexOf(d, s);
      if (close <= s || text.charCodeAt(close - 1) === 0x20) return undefined;
      const body = text.slice(s, close);
      if (/[*`[\]$!]/.test(body) || unsafeProse.test(body) || autolinkHint.test(body)) return undefined;
      if (!flush(pos)) return undefined;
      parts.push(bold ? `<strong>${body}</strong>` : `<em>${body}</em>`);
      plain += body; pos = run = close + d.length;
    } else if (ch === 0x5b || (ch === 0x21 && text.charCodeAt(pos + 1) === 0x5b)) {
      const isImg = ch === 0x21;
      const cb = text.indexOf("]", pos + (isImg ? 2 : 1));
      if (cb === -1 || text.charCodeAt(cb + 1) !== 0x28) return undefined;
      const label = text.slice(pos + (isImg ? 2 : 1), cb);
      if (/[[*`!$"]/.test(label) || unsafeProse.test(label) || autolinkHint.test(label)) return undefined;
      const cp = text.indexOf(")", cb + 2);
      if (cp === -1) return undefined;
      const url = text.slice(cb + 2, cp);
      if (!/^[A-Za-z0-9._~:/?#[\]@!$&'*+,;=-]+$/.test(url)) return undefined;
      if (!flush(pos)) return undefined;
      if (isImg) parts.push(`<img src="${url}" alt="${label}">`);
      else { parts.push(`<a href="${url}">${label}</a>`); plain += label; }
      pos = run = cp + 1;
    } else {
      pos += 1;
    }
  }
  if (!flush(len)) return undefined;
  return { parts, plain };
}

function splitRow(line: string): string[] | undefined {
  const t = line.trim();
  return !t.startsWith("|") || !t.endsWith("|") || t.includes("\\") ? undefined : t.slice(1, -1).split("|").map((c) => c.trim());
}

function parseAligns(line: string): Array<"" | "left" | "right" | "center"> | undefined {
  const cells = splitRow(line);
  if (!cells?.length) return undefined;
  const out: Array<"" | "left" | "right" | "center"> = [];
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
