import type { ExportHTMLPayload, ExportHTMLResultPayload, ExportResourceDescriptor, ExportResourceKind, ExportResourceOutcome } from "./bridge";
import { flushCodeHighlights } from "./code-highlight";
import { isStrictFontDataURI, isStrictImageDataURI, rewriteCSSURLs, sanitizeCSSURLs, sanitizeStyleText } from "./css-sanitize";
import { escapeHtml } from "./mdx";
export { sanitizeStyleText };
export { measureExportPDFSpans } from "./export-pdf-measure";

export const EXPORT_CSP =
  "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; media-src 'none'; object-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'";
export const EXPORT_IMAGE_PLACEHOLDER_LABEL = "Image unavailable in export";
export const EXPORT_IMAGE_SIZE_LIMIT_REASON = "Export image size limit";
export const MAXIMUM_EXPORT_HTML_UTF8_BYTES = 64 * 1024 * 1024;

export type FrozenExportTheme = "light" | "dark";
export type ExportImageDecoder = (dataURI: string) => Promise<boolean>;
export interface ExportHTMLHost {
  previewRoot: HTMLElement; latestRenderID: number; documentTheme: string; bundledStyleText?: string;
  collectStyleText: () => string | Promise<string>; waitForFonts: () => Promise<void>;
  decodeImage?: ExportImageDecoder; maximumHTMLUTF8Bytes?: number; postResult: (payload: ExportHTMLResultPayload) => void;
}
export interface ResolvedResourceOutcome { kind: ExportResourceKind; dataURI: string | null; reason: string | null; ownsDataURI: boolean }
export interface ExportImageSlot { placeholder: HTMLSpanElement; candidate: HTMLImageElement | null; dataURI: string | null; decoded: boolean; fallbackLabel: string }
interface PendingExport { exportID: number; renderID: number; documentTitle: string | null; finalizing: boolean; resources: ExportResourceDescriptor[] }

const generatedSVGSelector = ".katex, .mermaid-rendered", svgNS = "http://www.w3.org/2000/svg", encoder = new TextEncoder();
const removedURLAttrs = new Set(["action", "archive", "background", "cite", "codebase", "dynsrc", "formaction", "icon", "longdesc", "lowsrc", "manifest", "ping", "poster", "srcset", "usemap", "xml:base"]);
const cssSVGAttrs = new Set(["clip-path", "cursor", "fill", "filter", "marker-end", "marker-mid", "marker-start", "mask", "stroke"]);

let pendingExport: PendingExport | null = null;
export function resetExportHTMLSession(): void { pendingExport = null; }
export const utf8ByteLength = (value: string): number => encoder.encode(value).length;
export const isExportBlocked = (root: HTMLElement): string | null =>
  root.classList.contains("preview-stale") || root.querySelector(".mdx-error-banner") ? "mdx-stale-or-error" : root.querySelector(".mermaid-pending") ? "mermaid-pending" : null;
export const freezeExportTheme = (theme: string): FrozenExportTheme =>
  theme === "dark" || theme === "light" ? theme : globalThis.matchMedia?.("(prefers-color-scheme: dark)").matches === true ? "dark" : "light";

/** BUG-19: collects bundled CSS + inline `<style>` tags (skipping PDF overflow style & never duplicating bundle.css). */
export function collectPreviewStyleText(doc: Document, bundledCSS = ""): string {
  const parts: string[] = bundledCSS ? [bundledCSS] : [];
  for (const style of doc.querySelectorAll("style")) if (style.id !== "plainsong-export-layout" && style.textContent) parts.push(style.textContent);
  return parts.join("\n");
}

export function collectFontResources(...cssTexts: string[]): ExportResourceDescriptor[] {
  const seen = new Set<string>(), out: ExportResourceDescriptor[] = [];
  for (const css of cssTexts) {
    rewriteCSSURLs(css, (v, raw) => {
      const src = v?.trim() ?? "";
      if (src && !src.startsWith("#") && !/^data:/iu.test(src) && !seen.has(src)) { seen.add(src); out.push({ resourceID: `font-${out.length}`, kind: "font", src }); }
      return raw;
    });
  }
  return out;
}

export function embedFontSources(css: string, descriptors: readonly ExportResourceDescriptor[], outcomes: ReadonlyMap<string, ResolvedResourceOutcome>): { css: string; allowedFontDataURIs: Set<string> } {
  const embedded = new Map<string, string>();
  for (const d of descriptors) {
    const o = d.kind === "font" ? outcomes.get(d.resourceID) : undefined;
    if (o?.kind === "font" && o.dataURI && isStrictFontDataURI(o.dataURI)) embedded.set(d.src, o.dataURI);
  }
  const rewritten = rewriteCSSURLs(css, (v, raw) => { const uri = v === null ? undefined : embedded.get(v.trim()); return uri ? `url("${uri}")` : raw; });
  return { css: rewritten, allowedFontDataURIs: new Set(embedded.values()) };
}

export function resolveResourceOutcomes(descriptors: readonly ExportResourceDescriptor[], outcomes: readonly ExportResourceOutcome[]): Map<string, ResolvedResourceOutcome> {
  const kinds = new Map(descriptors.map((d) => [d.resourceID, d.kind])), counts = new Map<string, number>(), resolved = new Map<string, ResolvedResourceOutcome>();
  for (const o of outcomes) counts.set(o.resourceID, (counts.get(o.resourceID) ?? 0) + 1);
  for (const o of outcomes) {
    if (counts.get(o.resourceID) !== 1 || kinds.get(o.resourceID) !== o.kind) continue;
    const reason = o.reason ?? null, omitted: ResolvedResourceOutcome = { kind: o.kind, dataURI: null, reason, ownsDataURI: false };
    if (o.action !== "embed") { resolved.set(o.resourceID, omitted); continue; }
    if (o.dataURIFrom != null) {
      const src = resolved.get(o.dataURIFrom);
      resolved.set(o.resourceID, o.dataURI == null && src?.ownsDataURI && src.kind === o.kind ? { kind: o.kind, dataURI: src.dataURI, reason, ownsDataURI: false } : omitted);
    } else {
      const uri = o.dataURI ?? "", valid = o.kind === "image" ? isStrictImageDataURI(uri) : isStrictFontDataURI(uri);
      resolved.set(o.resourceID, valid ? { kind: o.kind, dataURI: uri, reason, ownsDataURI: true } : omitted);
    }
  }
  return resolved;
}

export const exportImageSource = (img: HTMLImageElement): string => img.getAttribute("src") ?? img.dataset.plainsongBlockedSrc ?? img.dataset.plainsongOriginalSrc ?? "";
export const collectImageResources = (root: ParentNode): ExportResourceDescriptor[] =>
  Array.from(root.querySelectorAll("img"), (img, i) => ({ resourceID: `image-${i}`, kind: "image" as const, src: exportImageSource(img) }));

export function sanitizeStaticClone(root: HTMLElement, allowedFonts: ReadonlySet<string> = new Set()): void {
  root.querySelectorAll("script, iframe, frame, object, embed, applet, form, link, meta, base").forEach((n) => n.remove());
  for (const svg of Array.from(root.querySelectorAll("svg"))) if (!svg.closest(generatedSVGSelector)) svg.remove();
  for (const style of root.querySelectorAll("style")) style.textContent = sanitizeStyleText(style.textContent ?? "", allowedFonts);
  for (const cb of root.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')) { cb.disabled = true; cb.removeAttribute("data-task-checkbox"); }
  for (const node of Array.from(root.querySelectorAll("*"))) {
    const isSVG = node.namespaceURI === svgNS;
    for (const attr of Array.from(node.attributes)) {
      const name = attr.name.toLowerCase();
      if (name.startsWith("on") || removedURLAttrs.has(name) || (name === "data" && node.tagName === "OBJECT")) node.removeAttribute(attr.name);
      else if (name === "style") node.setAttribute(attr.name, sanitizeStyleText(attr.value, allowedFonts));
      else if (isSVG && cssSVGAttrs.has(name)) { const cleaned = sanitizeCSSURLs(attr.value, allowedFonts); if (cleaned !== attr.value) node.setAttribute(attr.name, cleaned); }
      else if ((name === "href" || name === "xlink:href" || name === "src") && !isRetainedURL(node, name, attr.value)) node.removeAttribute(attr.name);
    }
  }
  for (const img of Array.from(root.querySelectorAll("img"))) {
    if (!isStrictImageDataURI(img.getAttribute("src") ?? "")) img.replaceWith(placeholderElement(img, placeholderLabel(img, null)));
  }
}

export function detachExportImages(images: readonly HTMLImageElement[], outcomes: ReadonlyMap<string, ResolvedResourceOutcome>, allowedFonts: ReadonlySet<string>): ExportImageSlot[] {
  return images.map((image, i) => {
    const o = outcomes.get(`image-${i}`), dataURI = o?.kind === "image" ? o.dataURI : null, fallbackLabel = placeholderLabel(image, null);
    const placeholder = placeholderElement(image, dataURI ? EXPORT_IMAGE_SIZE_LIMIT_REASON : placeholderLabel(image, o?.reason));
    image.replaceWith(placeholder);
    const slot: ExportImageSlot = { placeholder, candidate: null, dataURI: null, decoded: false, fallbackLabel };
    if (dataURI && isStrictImageDataURI(dataURI)) {
      image.setAttribute("src", dataURI);
      const holder = image.ownerDocument.createElement("div"); holder.append(image); sanitizeStaticClone(holder, allowedFonts);
      const kept = holder.childNodes.length === 1 && holder.firstChild === image && image.getAttribute("src") === dataURI;
      image.remove();
      if (kept) { slot.candidate = image; slot.dataURI = dataURI; } else replacePlaceholder(slot, fallbackLabel);
    } else if (dataURI) replacePlaceholder(slot, fallbackLabel);
    return slot;
  });
}

export async function decodeImageCandidates(slots: readonly ExportImageSlot[], decode: ExportImageDecoder): Promise<void> {
  const results = new Map<string, Promise<boolean>>();
  await Promise.all(slots.map(async (slot) => {
    if (!slot.candidate || !slot.dataURI) return;
    const uri = slot.dataURI;
    let res = results.get(uri);
    if (!res) { res = Promise.resolve().then(() => decode(uri)).catch(() => false); results.set(uri, res); }
    if ((await res) === true) slot.decoded = true;
    else { slot.candidate = null; slot.dataURI = null; replacePlaceholder(slot, slot.fallbackLabel); }
  }));
}

export function applySerializedImageBudget(options: { clone: HTMLElement; slots: readonly ExportImageSlot[]; measure: (bodyHTML: string) => number | null; limit: number }): { status: "ok" | "base-too-large"; byteLength: number } {
  const baseLength = options.measure(options.clone.innerHTML);
  if (baseLength === null || baseLength > options.limit) return { status: "base-too-large", byteLength: baseLength ?? Number.POSITIVE_INFINITY };
  let used = baseLength;
  for (const slot of options.slots) {
    if (!slot.candidate || !slot.dataURI || !slot.decoded || !options.clone.contains(slot.placeholder)) continue;
    slot.candidate.setAttribute("src", "");
    const delta = utf8ByteLength(slot.candidate.outerHTML) + slot.dataURI.length - utf8ByteLength(slot.placeholder.outerHTML);
    slot.candidate.setAttribute("src", slot.dataURI);
    if (used + delta > options.limit) continue;
    slot.placeholder.replaceWith(slot.candidate); used += delta;
  }
  return { status: "ok", byteLength: used };
}

export function buildStaticExportHTML(options: { bodyHTML: string; frozenTheme: FrozenExportTheme; styleText: string; title: string; allowedFontDataURIs?: ReadonlySet<string>; maximumUTF8Bytes?: number; styleAlreadySanitized?: boolean }): { html: string } | { failed: string } {
  const safeCSS = options.styleAlreadySanitized ? options.styleText : sanitizeStyleText(options.styleText, options.allowedFontDataURIs ?? new Set());
  const html = formatExportHTML(options.frozenTheme, options.title.trim() || "Untitled", safeCSS, options.bodyHTML);
  const limit = Math.min(options.maximumUTF8Bytes ?? MAXIMUM_EXPORT_HTML_UTF8_BYTES, MAXIMUM_EXPORT_HTML_UTF8_BYTES);
  return utf8ByteLength(html) > limit ? { failed: "html-too-large" } : { html };
}

export async function decodeExportImageDataURI(dataURI: string): Promise<boolean> {
  const img = new Image(); img.src = dataURI;
  try { await img.decode(); } catch { return false; }
  return img.naturalWidth > 0 && img.naturalHeight > 0;
}

export async function handleExportHTML(payload: ExportHTMLPayload, host: ExportHTMLHost): Promise<void> {
  const fail = (reason: string): void => {
    if (pendingExport?.exportID === payload.exportID && pendingExport.renderID === payload.renderID) pendingExport = null;
    host.postResult({ exportID: payload.exportID, renderID: payload.renderID, state: { kind: "failed", reason } });
  };
  try {
    if (payload.renderID !== host.latestRenderID) return fail("stale-render");
    const blocked = isExportBlocked(host.previewRoot);
    if (blocked) return fail(blocked);
    if (payload.phase === "discovery") {
      flushCodeHighlights(host.previewRoot);
      const inlineCSS = Array.from(host.previewRoot.querySelectorAll("style"), (s) => s.textContent ?? "");
      const resources = [...collectImageResources(host.previewRoot), ...collectFontResources(host.bundledStyleText ?? "", ...inlineCSS)];
      pendingExport = { exportID: payload.exportID, renderID: payload.renderID, documentTitle: payload.documentTitle ?? null, finalizing: false, resources };
      host.postResult({ exportID: payload.exportID, renderID: payload.renderID, state: { kind: "resourcesNeeded", resources } });
      return;
    }
    const session = pendingExport;
    if (!session || payload.phase !== "finalization" || session.exportID !== payload.exportID || session.renderID !== payload.renderID || session.finalizing) return fail("invalid-finalization");
    session.finalizing = true;
    const superseded = () => pendingExport !== session, inert = host.previewRoot.ownerDocument.implementation.createHTMLDocument("");
    const clone = inert.importNode(host.previewRoot, true), images = Array.from(clone.querySelectorAll("img"));
    const discovered = session.resources.filter((d) => d.kind === "image");
    if (discovered.length !== images.length || !discovered.every((d, i) => d.resourceID === `image-${i}` && d.src === exportImageSource(images[i]!))) return fail("resources-changed");
    const outcomes = resolveResourceOutcomes(session.resources, payload.resourceOutcomes);
    const fonts = embedFontSources(await host.collectStyleText(), session.resources, outcomes);
    if (superseded()) return fail("superseded");
    const safeCSS = sanitizeStyleText(fonts.css, fonts.allowedFontDataURIs), title = session.documentTitle?.trim() || firstHeadingText(clone);
    const frozenTheme = freezeExportTheme(host.documentTheme), limit = Math.min(host.maximumHTMLUTF8Bytes ?? MAXIMUM_EXPORT_HTML_UTF8_BYTES, MAXIMUM_EXPORT_HTML_UTF8_BYTES);
    const shellBytes = utf8ByteLength(formatExportHTML(frozenTheme, title.trim() || "Untitled", safeCSS, ""));
    const slots = detachExportImages(images, outcomes, fonts.allowedFontDataURIs);
    sanitizeStaticClone(clone, fonts.allowedFontDataURIs);
    await decodeImageCandidates(slots, host.decodeImage ?? (async (uri) => isStrictImageDataURI(uri)));
    if (superseded()) return fail("superseded");
    const budget = applySerializedImageBudget({ clone, slots, limit, measure: (body) => { const n = shellBytes + utf8ByteLength(body); return n > limit ? null : n; } });
    if (budget.status === "base-too-large") return fail("html-too-large");
    await host.waitForFonts();
    if (superseded() || isExportBlocked(host.previewRoot)) return fail(superseded() ? "superseded" : "became-unready");
    const decoded = new Set(slots.flatMap((s) => (s.decoded && s.candidate ? [s.candidate] : [])));
    if (!Array.from(clone.querySelectorAll("img")).every((img) => decoded.has(img))) return fail("image-undecoded");
    const built = buildStaticExportHTML({ bodyHTML: clone.innerHTML, frozenTheme, styleText: safeCSS, title, allowedFontDataURIs: fonts.allowedFontDataURIs, maximumUTF8Bytes: limit, styleAlreadySanitized: true });
    if ("failed" in built) return fail(built.failed);
    const frag = inert.createDocumentFragment(); while (clone.firstChild) frag.appendChild(clone.firstChild);
    host.previewRoot.replaceChildren(frag); pendingExport = null;
    host.postResult({ exportID: payload.exportID, renderID: payload.renderID, state: { kind: "ready", html: built.html } });
  } catch { fail("serialization-failed"); }
}

const formatExportHTML = (theme: FrozenExportTheme, title: string, safeCSS: string, bodyHTML: string): string =>
  `<!DOCTYPE html>\n<html data-theme="${theme}">\n<head>\n<meta charset="utf-8">\n<meta http-equiv="Content-Security-Policy" content="${EXPORT_CSP}">\n<title>${escapeHtml(title)}</title>\n<style>${safeCSS}</style>\n</head>\n<body>\n<main id="preview-root">${bodyHTML}</main>\n</body>\n</html>\n`;
const placeholderLabel = (img: HTMLImageElement, reason?: string | null): string =>
  reason === EXPORT_IMAGE_SIZE_LIMIT_REASON ? EXPORT_IMAGE_SIZE_LIMIT_REASON : img.getAttribute("alt")?.trim() || EXPORT_IMAGE_PLACEHOLDER_LABEL;
const firstHeadingText = (root: ParentNode): string =>
  Array.from(root.querySelectorAll("h1, h2, h3, h4, h5, h6")).find((h) => !h.closest(".mdx-component-card"))?.textContent?.trim() || "Untitled";

function placeholderElement(owner: Element, label: string): HTMLSpanElement {
  const span = owner.ownerDocument.createElement("span");
  span.className = "export-image-placeholder"; span.setAttribute("role", "img"); span.setAttribute("aria-label", label); span.textContent = label;
  return span;
}

function replacePlaceholder(slot: ExportImageSlot, label: string): void {
  const next = placeholderElement(slot.placeholder, label);
  slot.placeholder.replaceWith(next); slot.placeholder = next;
}

function isRetainedURL(node: Element, name: string, value: string): boolean {
  const t = value.trim();
  if (node.tagName === "IMG" && name === "src") return isStrictImageDataURI(t);
  if (name !== "href" && name !== "xlink:href") return false;
  if (node.closest("svg") || t.startsWith("#")) return t.startsWith("#") && !t.startsWith("#//") && !t.includes("\\");
  try { const p = new URL(t).protocol; return p === "https:" || p === "http:" || p === "mailto:"; } catch { return false; }
}
