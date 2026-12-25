// Shared fail-closed CSS Syntax Level 3 URL scanner for static export and Mermaid SVG sanitization.
// Slice-based emission avoids O(N) per-char concatenation on large embedded font stylesheets.

export type CSSURLRewriter = (value: string | null, raw: string) => string;

export const strictImageDataURIPattern = /^data:image\/(?:png|jpeg|gif|webp);base64,[A-Za-z0-9+/]*={0,2}$/u;
export const strictFontDataURIPattern = /^data:font\/woff2;base64,[A-Za-z0-9+/]*={0,2}$/u;
export const isStrictImageDataURI = (v: string): boolean => strictImageDataURIPattern.test(v);
export const isStrictFontDataURI = (v: string): boolean => strictFontDataURIPattern.test(v);

const urlFunctions = new Set([
  "image-set", "-webkit-image-set", "image", "-webkit-image",
  "cross-fade", "-webkit-cross-fade", "element", "-moz-element", "src",
]);
const droppedAtRules = new Set(["import", "namespace"]);
const fragmentPattern = /^#[A-Za-z0-9_.:-]+$/u;
const emptySet: ReadonlySet<string> = new Set();

export interface SanitizeCSSOptions {
  dropFontFace?: boolean;
  blockedReplacement?: string;
  quoteFragments?: boolean;
  onBlocked?: () => void;
}

export function rewriteCSSURLs(
  css: string,
  rewrite: CSSURLRewriter,
  dropFontFace = false,
  onBlocked?: () => void,
): string {
  const parts: string[] = [];
  let copyStart = 0;
  let i = 0;
  const len = css.length;
  const emit = (end: number, replacement: string): void => {
    if (i > copyStart) parts.push(css.slice(copyStart, i));
    if (replacement) parts.push(replacement);
    copyStart = end;
    i = end;
  };

  while (i < len) {
    const ch = css.charCodeAt(i);
    if (ch === 0x2f && css.charCodeAt(i + 1) === 0x2a) {
      const close = css.indexOf("*/", i + 2);
      i = close === -1 ? len : close + 2;
    } else if (ch === 0x22 || ch === 0x27) {
      i = consumeString(css, i).end;
    } else if (ch === 0x40) {
      const name = consumeName(css, i + 1);
      const lowered = name?.value.toLowerCase() ?? "";
      if (name && (droppedAtRules.has(lowered) || (dropFontFace && lowered === "font-face"))) {
        onBlocked?.();
        // BUG-01: prevent adjacent tokens (`@im@font-face{}port`) from fusing into `@import` / `url(`.
        const prev = i > 0 ? css.charCodeAt(i - 1) : 0;
        const sep = i > 0 && !isSpace(prev) && prev !== 0x3b && prev !== 0x7b && prev !== 0x7d ? " " : "";
        emit(skipAtRule(css, name.end), sep);
      } else {
        i = name ? name.end : i + 1;
      }
    } else if (startsName(css, i)) {
      const name = consumeName(css, i);
      if (!name) { i += 1; continue; }
      if (css.charCodeAt(name.end) === 0x28) {
        const fn = name.value.toLowerCase();
        if (fn === "url") {
          const url = consumeURL(css, name.end + 1);
          const raw = css.slice(i, url.end);
          const next = rewrite(url.value, raw);
          if (next !== raw) emit(url.end, next);
          else i = url.end;
          continue;
        }
        if (urlFunctions.has(fn)) {
          onBlocked?.();
          emit(skipBlock(css, name.end + 1), "none");
          continue;
        }
      }
      i = name.end;
    } else {
      i += 1;
    }
  }
  if (copyStart === 0) return css;
  if (copyStart < len) parts.push(css.slice(copyStart));
  return parts.join("");
}

export function sanitizeCSSURLs(
  css: string,
  allowedFonts: ReadonlySet<string> = emptySet,
  options?: SanitizeCSSOptions,
): string {
  const blocked = options?.blockedReplacement ?? "url()";
  const quoteFragments = options?.quoteFragments ?? true;
  return rewriteCSSURLs(
    css,
    (value) => {
      if (value !== null && isAllowedCSSURL(value, allowedFonts)) {
        return !quoteFragments && value.startsWith("#") ? `url(${value})` : `url("${value}")`;
      }
      options?.onBlocked?.();
      return blocked;
    },
    options?.dropFontFace ?? false,
    options?.onBlocked,
  );
}

export function isAllowedCSSURL(value: string, allowedFonts: ReadonlySet<string>): boolean {
  return fragmentPattern.test(value) || (allowedFonts.has(value) && isStrictFontDataURI(value));
}

export function sanitizeStyleText(
  css: string,
  allowedFonts: ReadonlySet<string> = emptySet,
  options?: SanitizeCSSOptions,
): string {
  return sanitizeCSSURLs(css.includes("<") ? css.replace(/</gu, "\\3c ") : css, allowedFonts, options);
}

const isName = (c: number) =>
  (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39) || c === 0x5f || c === 0x2d || c >= 0x80;
const isNewline = (c: number) => c === 0x0a || c === 0x0d || c === 0x0c;
const isSpace = (c: number) => c === 0x20 || c === 0x09 || isNewline(c);
const isHex = (c: number) => (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66);
const isEscape = (s: string, i: number) => s.charCodeAt(i) === 0x5c && !isNewline(s.charCodeAt(i + 1));
const startsName = (s: string, i: number) => isName(s.charCodeAt(i)) || isEscape(s, i);

function consumeName(css: string, start: number): { value: string; end: number } | null {
  let i = start;
  while (i < css.length && isName(css.charCodeAt(i))) i += 1;
  if (i >= css.length || !isEscape(css, i)) return i === start ? null : { value: css.slice(start, i), end: i };
  let value = css.slice(start, i);
  while (i < css.length) {
    if (isName(css.charCodeAt(i))) {
      const run = i;
      while (i < css.length && isName(css.charCodeAt(i))) i += 1;
      value += css.slice(run, i);
    } else if (isEscape(css, i)) {
      const esc = consumeEscape(css, i + 1);
      value += esc.value;
      i = esc.end;
    } else break;
  }
  return { value, end: i };
}

function consumeEscape(css: string, start: number): { value: string; end: number } {
  if (start >= css.length) return { value: "\uFFFD", end: start };
  let i = start;
  while (i < css.length && i - start < 6 && isHex(css.charCodeAt(i))) i += 1;
  if (i === start) {
    const cp = css.codePointAt(start) ?? 0xfffd;
    return { value: String.fromCodePoint(cp), end: start + (cp > 0xffff ? 2 : 1) };
  }
  const cp = Number.parseInt(css.slice(start, i), 16);
  if (css.charCodeAt(i) === 0x0d && css.charCodeAt(i + 1) === 0x0a) i += 2;
  else if (isSpace(css.charCodeAt(i))) i += 1;
  return { value: cp > 0 && cp <= 0x10ffff && (cp < 0xd800 || cp > 0xdfff) ? String.fromCodePoint(cp) : "\uFFFD", end: i };
}

function consumeString(css: string, start: number): { value: string; end: number; terminated: boolean } {
  const quote = css.charCodeAt(start);
  let i = start + 1;
  let run = i;
  let parts: string[] | undefined;
  const finish = (end: number, terminated: boolean) => {
    const tail = css.slice(run, i);
    return { value: parts ? (parts.push(tail), parts.join("")) : tail, end, terminated };
  };
  while (i < css.length) {
    const c = css.charCodeAt(i);
    if (c === quote) return finish(i + 1, true);
    if (isNewline(c)) return finish(i, false);
    if (c === 0x5c) {
      parts ??= [];
      if (i > run) parts.push(css.slice(run, i));
      if (i + 1 >= css.length) i += 1;
      else if (isNewline(css.charCodeAt(i + 1))) i += css.charCodeAt(i + 1) === 0x0d && css.charCodeAt(i + 2) === 0x0a ? 3 : 2;
      else { const esc = consumeEscape(css, i + 1); parts.push(esc.value); i = esc.end; }
      run = i;
      continue;
    }
    i += 1;
  }
  return finish(i, false);
}

function skipSpace(css: string, i: number): number {
  while (i < css.length && isSpace(css.charCodeAt(i))) i += 1;
  return i;
}

function consumeURL(css: string, start: number): { value: string | null; end: number } {
  let i = skipSpace(css, start);
  const first = css.charCodeAt(i);
  if (first === 0x22 || first === 0x27) {
    const str = consumeString(css, i);
    i = skipSpace(css, str.end);
    return str.terminated && css.charCodeAt(i) === 0x29 ? { value: str.value, end: i + 1 } : { value: null, end: skipBlock(css, i) };
  }
  let run = i;
  let parts: string[] | undefined;
  while (i < css.length) {
    const c = css.charCodeAt(i);
    if (c === 0x29 || isSpace(c)) {
      const tail = css.slice(run, i);
      const next = c === 0x29 ? i : skipSpace(css, i);
      if (css.charCodeAt(next) === 0x29) return { value: parts ? (parts.push(tail), parts.join("")) : tail, end: next + 1 };
      return { value: null, end: skipBadURL(css, next) };
    }
    if (c === 0x22 || c === 0x27 || c === 0x28 || c <= 0x08 || c === 0x0b || (c >= 0x0e && c <= 0x1f) || c === 0x7f) {
      return { value: null, end: skipBadURL(css, i) };
    }
    if (c === 0x5c) {
      if (!isEscape(css, i)) return { value: null, end: skipBadURL(css, i) };
      parts ??= [];
      if (i > run) parts.push(css.slice(run, i));
      const esc = consumeEscape(css, i + 1);
      parts.push(esc.value);
      i = esc.end;
      run = i;
      continue;
    }
    i += 1;
  }
  return { value: null, end: css.length };
}

function skipBadURL(css: string, i: number): number {
  while (i < css.length) {
    const c = css.charCodeAt(i);
    if (c === 0x29) return i + 1;
    if (c === 0x7d) return i;
    i = isEscape(css, i) ? consumeEscape(css, i + 1).end : i + 1;
  }
  return css.length;
}

function skipBlock(css: string, i: number): number {
  let depth = 1;
  while (i < css.length) {
    const next = skipAtomic(css, i);
    if (next !== i) { i = next; continue; }
    const c = css.charCodeAt(i);
    if (depth === 1 && (c === 0x7d || c === 0x5d)) return i;
    if (c === 0x28 || c === 0x5b || c === 0x7b) depth += 1;
    else if (c === 0x29 || c === 0x5d || c === 0x7d) depth -= 1;
    i += 1;
    if (depth === 0) return i;
  }
  return css.length;
}

/** BUG-20: clamps depth at 0 so an unmatched `)` cannot make `skipAtRule` swallow the rest of the CSS. */
function skipAtRule(css: string, i: number): number {
  let depth = 0;
  while (i < css.length) {
    const next = skipAtomic(css, i);
    if (next !== i) { i = next; continue; }
    const c = css.charCodeAt(i);
    if (depth === 0 && c === 0x3b) return i + 1;
    if (depth === 0 && c === 0x7d) return i;
    if (c === 0x28 || c === 0x5b || c === 0x7b) depth += 1;
    else if (c === 0x29 || c === 0x5d || c === 0x7d) {
      if (depth > 0) depth -= 1;
      if (depth === 0 && c === 0x7d) return i + 1;
    }
    i += 1;
  }
  return css.length;
}

function skipAtomic(css: string, i: number): number {
  const c = css.charCodeAt(i);
  if (c === 0x2f && css.charCodeAt(i + 1) === 0x2a) {
    const close = css.indexOf("*/", i + 2);
    return close === -1 ? css.length : close + 2;
  }
  if (c === 0x22 || c === 0x27) return consumeString(css, i).end;
  return isEscape(css, i) ? consumeEscape(css, i + 1).end : i;
}
