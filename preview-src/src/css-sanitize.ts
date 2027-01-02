// Shared fail-closed CSS Syntax Level 3 URL scanner for static export and Mermaid SVG sanitization.

/**
 * Receives the decoded URL (`null` when the construct is malformed or unterminated) and
 * the exact source text of the whole `url(...)` construct; returns its replacement.
 */
export type CSSURLRewriter = (value: string | null, raw: string) => string;
export interface SanitizeCSSOptions {
  dropFontFace?: boolean;
  blockedReplacement?: string;
  quoteFragments?: boolean;
  onBlocked?: () => void;
}

// PreviewKit serializes every accepted resource in exactly this normalized form. Anything
// else fails closed; the base64 alphabet also needs no HTML attribute escaping, which the
// serialized-size budget relies on.
export const strictImageDataURIPattern = /^data:image\/(?:png|jpeg|gif|webp);base64,[A-Za-z0-9+/]*={0,2}$/u;
export const strictFontDataURIPattern = /^data:font\/woff2;base64,[A-Za-z0-9+/]*={0,2}$/u;
export const isStrictImageDataURI = (v: string): boolean => strictImageDataURIPattern.test(v);
export const isStrictFontDataURI = (v: string): boolean => strictFontDataURIPattern.test(v);

const urlFunctions = new Set([
  "image-set",
  "-webkit-image-set",
  "image",
  "-webkit-image",
  "cross-fade",
  "-webkit-cross-fade",
  "element",
  "-moz-element",
  "src",
]);
const droppedAtRules = new Set(["import", "namespace"]),
  fragmentPattern = /^#[A-Za-z0-9_.:-]+$/u,
  emptySet: ReadonlySet<string> = new Set();

export function rewriteCSSURLs(
  css: string,
  rewrite: CSSURLRewriter,
  dropFontFace = false,
  onBlocked?: () => void,
): string {
  const parts: string[] = [],
    len = css.length;
  let copyStart = 0,
    i = 0;
  const emit = (end: number, replacement: string): void => {
    if (i > copyStart) parts.push(css.slice(copyStart, i));
    if (replacement) parts.push(replacement);
    copyStart = i = end;
  };
  while (i < len) {
    const ch = css.charCodeAt(i);
    if (ch === 0x2f && css.charCodeAt(i + 1) === 0x2a) {
      const close = css.indexOf("*/", i + 2);
      i = close === -1 ? len : close + 2;
    } else if (ch === 0x22 || ch === 0x27) i = consumeString(css, i).end;
    else if (ch === 0x40) {
      const name = consumeName(css, i + 1),
        lowered = name?.value.toLowerCase() ?? "";
      if (name && (droppedAtRules.has(lowered) || (dropFontFace && lowered === "font-face"))) {
        onBlocked?.();
        // BUG-01: prevent adjacent tokens (`@im@font-face{}port`) from fusing into `@import` / `url(`.
        const prev = i > 0 ? css.charCodeAt(i - 1) : 0;
        emit(
          skipDelimited(css, name.end, true),
          i > 0 && !isSpace(prev) && prev !== 0x3b && prev !== 0x7b && prev !== 0x7d ? " " : "",
        );
      } else i = name ? name.end : i + 1;
    } else if (startsName(css, i)) {
      const name = consumeName(css, i);
      if (!name) {
        i += 1;
        continue;
      }
      if (css.charCodeAt(name.end) === 0x28) {
        const fn = name.value.toLowerCase();
        if (fn === "url") {
          const url = consumeURL(css, name.end + 1),
            raw = css.slice(i, url.end),
            next = rewrite(url.value, raw);
          if (next !== raw) emit(url.end, next);
          else i = url.end;
          continue;
        }
        if (urlFunctions.has(fn)) {
          onBlocked?.();
          emit(skipDelimited(css, name.end + 1, false), "none");
          continue;
        }
      }
      i = name.end;
    } else i += 1;
  }
  if (copyStart === 0) return css;
  if (copyStart < len) parts.push(css.slice(copyStart));
  return parts.join("");
}

/** Keeps only same-document fragments and Swift-embedded manifest font data. */
export function sanitizeCSSURLs(
  css: string,
  allowedFonts: ReadonlySet<string> = emptySet,
  options?: SanitizeCSSOptions,
): string {
  const blocked = options?.blockedReplacement ?? "url()",
    quoteFragments = options?.quoteFragments ?? true;
  return rewriteCSSURLs(
    css,
    (value) => {
      if (value !== null && isAllowedCSSURL(value, allowedFonts))
        return !quoteFragments && value.startsWith("#") ? `url(${value})` : `url("${value}")`;
      options?.onBlocked?.();
      return blocked;
    },
    options?.dropFontFace ?? false,
    options?.onBlocked,
  );
}

export const isAllowedCSSURL = (value: string, allowedFonts: ReadonlySet<string>): boolean =>
  fragmentPattern.test(value) || (allowedFonts.has(value) && isStrictFontDataURI(value));
export const sanitizeStyleText = (
  css: string,
  allowedFonts: ReadonlySet<string> = emptySet,
  options?: SanitizeCSSOptions,
): string => sanitizeCSSURLs(css.includes("<") ? css.replace(/</gu, "\\3c ") : css, allowedFonts, options);

const isName = (c: number) =>
  (c >= 0x41 && c <= 0x5a) ||
  (c >= 0x61 && c <= 0x7a) ||
  (c >= 0x30 && c <= 0x39) ||
  c === 0x5f ||
  c === 0x2d ||
  c >= 0x80;
const isNewline = (c: number) => c === 0x0a || c === 0x0d || c === 0x0c;
const isSpace = (c: number) => c === 0x20 || c === 0x09 || isNewline(c);
const isHex = (c: number) => (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66);
const isEscape = (s: string, i: number) => s.charCodeAt(i) === 0x5c && !isNewline(s.charCodeAt(i + 1));
const startsName = (s: string, i: number) => isName(s.charCodeAt(i)) || isEscape(s, i);
const joinParts = (css: string, run: number, i: number, parts?: string[]): string => {
  const tail = css.slice(run, i);
  return parts ? (parts.push(tail), parts.join("")) : tail;
};
function skipSpace(css: string, i: number): number {
  while (i < css.length && isSpace(css.charCodeAt(i))) i += 1;
  return i;
}

function consumeName(css: string, start: number): { value: string; end: number } | null {
  let i = start;
  while (i < css.length && isName(css.charCodeAt(i))) i += 1;
  if (i >= css.length || !isEscape(css, i))
    return i === start ? null : { value: css.slice(start, i), end: i };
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
  return {
    value: cp > 0 && cp <= 0x10ffff && (cp < 0xd800 || cp > 0xdfff) ? String.fromCodePoint(cp) : "\uFFFD",
    end: i,
  };
}

function consumeString(css: string, start: number): { value: string; end: number; terminated: boolean } {
  const quote = css.charCodeAt(start);
  let i = start + 1,
    run = i,
    parts: string[] | undefined;
  while (i < css.length) {
    const c = css.charCodeAt(i);
    if (c === quote) return { value: joinParts(css, run, i, parts), end: i + 1, terminated: true };
    if (isNewline(c)) return { value: joinParts(css, run, i, parts), end: i, terminated: false };
    if (c === 0x5c) {
      parts ??= [];
      if (i > run) parts.push(css.slice(run, i));
      if (i + 1 >= css.length) i += 1;
      else if (isNewline(css.charCodeAt(i + 1)))
        i += css.charCodeAt(i + 1) === 0x0d && css.charCodeAt(i + 2) === 0x0a ? 3 : 2;
      else {
        const esc = consumeEscape(css, i + 1);
        parts.push(esc.value);
        i = esc.end;
      }
      run = i;
      continue;
    }
    i += 1;
  }
  return { value: joinParts(css, run, i, parts), end: i, terminated: false };
}

function consumeURL(css: string, start: number): { value: string | null; end: number } {
  let i = skipSpace(css, start);
  const first = css.charCodeAt(i);
  if (first === 0x22 || first === 0x27) {
    const str = consumeString(css, i);
    i = skipSpace(css, str.end);
    return str.terminated && css.charCodeAt(i) === 0x29
      ? { value: str.value, end: i + 1 }
      : { value: null, end: skipDelimited(css, i, false) };
  }
  let run = i,
    parts: string[] | undefined;
  while (i < css.length) {
    const c = css.charCodeAt(i);
    if (c === 0x29 || isSpace(c)) {
      const next = c === 0x29 ? i : skipSpace(css, i);
      return css.charCodeAt(next) === 0x29
        ? { value: joinParts(css, run, i, parts), end: next + 1 }
        : { value: null, end: skipBadURL(css, next) };
    }
    if (
      c === 0x22 ||
      c === 0x27 ||
      c === 0x28 ||
      c <= 0x08 ||
      c === 0x0b ||
      (c >= 0x0e && c <= 0x1f) ||
      c === 0x7f
    )
      return { value: null, end: skipBadURL(css, i) };
    if (c === 0x5c) {
      if (!isEscape(css, i)) return { value: null, end: skipBadURL(css, i) };
      parts ??= [];
      if (i > run) parts.push(css.slice(run, i));
      const esc = consumeEscape(css, i + 1);
      parts.push(esc.value);
      run = i = esc.end;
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

/** Skips a function block (`atRule=false`) or at-rule (`atRule=true`); BUG-20 clamps depth at 0. */
function skipDelimited(css: string, i: number, atRule: boolean): number {
  let depth = atRule ? 0 : 1;
  while (i < css.length) {
    const c = css.charCodeAt(i);
    if (c === 0x2f && css.charCodeAt(i + 1) === 0x2a) {
      const close = css.indexOf("*/", i + 2);
      i = close === -1 ? css.length : close + 2;
      continue;
    }
    if (c === 0x22 || c === 0x27) {
      i = consumeString(css, i).end;
      continue;
    }
    if (isEscape(css, i)) {
      i = consumeEscape(css, i + 1).end;
      continue;
    }
    if (atRule ? depth === 0 && c === 0x7d : depth === 1 && (c === 0x7d || c === 0x5d)) return i;
    if (atRule && depth === 0 && c === 0x3b) return i + 1;
    if (c === 0x28 || c === 0x5b || c === 0x7b) depth += 1;
    else if (c === 0x29 || c === 0x5d || c === 0x7d) {
      if (depth > 0) depth -= 1;
      if (atRule && depth === 0 && c === 0x7d) return i + 1;
    }
    i += 1;
    if (!atRule && depth === 0) return i;
  }
  return css.length;
}
