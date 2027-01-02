export function* cuts(text: string, fromOffset: number, fromLine: number, firstOffset: number) {
  let start = fromOffset,
    line = fromLine,
    openList = false,
    prevBlank = fromOffset > 0;
  while (start < text.length) {
    const nl = text.indexOf("\n", start),
      end = nl === -1 ? text.length : nl;
    // Like a footnote definition, a quote ends indented code or an open fence in a list its own way.
    const inOpenList = openList && text[start] === ">",
      mayStart = prevBlank && start >= firstOffset && start > fromOffset && !inOpenList;
    if (mayStart && startsSegment(text, start))
      yield { offset: start, line, hash: lineHash(text, start, end) };
    let blank = true;
    for (let i = start; i < end; i += 1) {
      const c = text.charCodeAt(i);
      if (c !== 0x20 && c !== 0x09 && c !== 0x0d) {
        blank = false;
        break;
      }
    }
    prevBlank = blank;
    if (!blank) {
      const content = text.slice(start, end);
      openList = listLine.test(content) && (openList || opensInList.test(content));
    }
    if (nl === -1) break;
    start = nl + 1;
    line += 1;
  }
}

/** A line of a list or of indented code, and what in it may still be open after a blank line. */
const listLine = /^\uFEFF?(?:[ \t]|[-+*]|\d{1,9}[.)])/u;
const opensInList = /`{3}|~{3}|\${2}| {4}|\t/u;

export function startsSegment(text: string, start: number): boolean {
  const c = text.charCodeAt(start);
  if (
    c === 0x20 ||
    c === 0x09 ||
    c === 0x0a ||
    c === 0x0d ||
    c === 0x2a ||
    c === 0x2b ||
    c === 0x2d ||
    c === 0xfeff ||
    // A footnote definition ends an open fence in the segment before it in its own way.
    (c === 0x5b && text.charCodeAt(start + 1) === 0x5e)
  )
    return false;
  let i = start;
  while (i < text.length && i - start < 9) {
    const d = text.charCodeAt(i);
    if (d < 0x30 || d > 0x39) break;
    i += 1;
  }
  return i === start || (text.charCodeAt(i) !== 0x2e && text.charCodeAt(i) !== 0x29);
}

/** FNV-1a over the first 64 UTF-16 units: cuts depend on nearby text only, so an edit
 * moves at most the cuts around it. */
function lineHash(text: string, start: number, end: number): number {
  let hash = 0x811c9dc5;
  for (let i = start, limit = Math.min(end, start + 64); i < limit; i += 1)
    hash = Math.imul(hash ^ text.charCodeAt(i), 0x01000193);
  return hash >>> 0;
}
