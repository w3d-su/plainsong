import type {
  ExportHTMLPayload,
  ExportHTMLResultPayload,
  ExportResourceDescriptor,
  ExportResourceOutcome,
} from "./bridge";
import { flushCodeHighlights } from "./code-highlight";
import { isStrictFontDataURI, isStrictImageDataURI, rewriteCSSURLs, sanitizeStyleText } from "./css-sanitize";
import {
  applySerializedImageBudget,
  collectImageResources,
  decodeImageCandidates,
  detachExportImages,
  type ExportImageDecoder,
  exportImageSource,
  type ResolvedResourceOutcome,
  utf8ByteLength,
} from "./export-images";
import { sanitizeStaticClone } from "./export-sanitize";
import { escapeHtml } from "./mdx";
export { sanitizeStyleText };
export { measureExportPDFSpans } from "./export-pdf-measure";

export const EXPORT_CSP =
  "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; media-src 'none'; object-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'";
export const MAXIMUM_EXPORT_HTML_UTF8_BYTES = 64 * 1024 * 1024;

export type FrozenExportTheme = "light" | "dark";
export interface ExportHTMLHost {
  /**
   * The dedicated offscreen export controller's preview root (D1); never the visible
   * pane's. Discovery finishes its code highlighting. Only a successful finalization
   * replaces its children, with the finalized static nodes, synchronously before `ready`
   * is posted. Failed or superseded finalizations leave it untouched.
   */
  previewRoot: HTMLElement;
  latestRenderID: number;
  documentTheme: string;
  bundledStyleText?: string;
  collectStyleText: () => string | Promise<string>;
  waitForFonts: () => Promise<void>;
  /** Defaults to accepting every strict data URI, for hosts without an image decoder. */
  decodeImage?: ExportImageDecoder;
  /** Test seam: can only tighten the D3 64 MiB limit. */
  maximumHTMLUTF8Bytes?: number;
  postResult: (payload: ExportHTMLResultPayload) => void;
}
interface PendingExport {
  exportID: number;
  renderID: number;
  documentTitle: string | null;
  finalizing: boolean;
  resources: ExportResourceDescriptor[];
}

let pendingExport: PendingExport | null = null;
export function resetExportHTMLSession(): void {
  pendingExport = null;
}
export const isExportBlocked = (root: HTMLElement): string | null =>
  root.classList.contains("preview-stale") || root.querySelector(".mdx-error-banner")
    ? "mdx-stale-or-error"
    : root.dataset.renderFailed !== undefined
      ? "render-failed"
      : root.querySelector(".mermaid-pending")
        ? "mermaid-pending"
        : null;
export const freezeExportTheme = (theme: string): FrozenExportTheme =>
  theme === "dark" || theme === "light"
    ? theme
    : globalThis.matchMedia?.("(prefers-color-scheme: dark)").matches === true
      ? "dark"
      : "light";

/** BUG-19: collects bundled CSS + inline `<style>` tags (skipping PDF overflow style & never duplicating bundle.css). */
export function collectPreviewStyleText(doc: Document, bundledCSS = ""): string {
  const parts: string[] = bundledCSS ? [bundledCSS] : [];
  for (const style of doc.querySelectorAll("style"))
    if (style.id !== "plainsong-export-layout" && style.textContent) parts.push(style.textContent);
  return parts.join("\n");
}

/** Numbers font descriptors once across every CSS source so resource IDs never collide. */
export function collectFontResources(...cssTexts: string[]): ExportResourceDescriptor[] {
  const seen = new Set<string>(),
    out: ExportResourceDescriptor[] = [];
  for (const css of cssTexts) {
    rewriteCSSURLs(css, (v, raw) => {
      const src = v?.trim() ?? "";
      if (src && !src.startsWith("#") && !/^data:/iu.test(src) && !seen.has(src)) {
        seen.add(src);
        out.push({ resourceID: `font-${out.length}`, kind: "font", src });
      }
      return raw;
    });
  }
  return out;
}

export function embedFontSources(
  css: string,
  descriptors: readonly ExportResourceDescriptor[],
  outcomes: ReadonlyMap<string, ResolvedResourceOutcome>,
): { css: string; allowedFontDataURIs: Set<string> } {
  const embedded = new Map<string, string>();
  for (const d of descriptors) {
    const o = d.kind === "font" ? outcomes.get(d.resourceID) : undefined;
    if (o?.kind === "font" && o.dataURI && isStrictFontDataURI(o.dataURI)) embedded.set(d.src, o.dataURI);
  }
  const rewritten = rewriteCSSURLs(css, (v, raw) => {
    const uri = v === null ? undefined : embedded.get(v.trim());
    return uri ? `url("${uri}")` : raw;
  });
  return { css: rewritten, allowedFontDataURIs: new Set(embedded.values()) };
}

/**
 * Indexes the finalization outcomes once by resource ID. Outcomes for undiscovered IDs,
 * duplicated IDs, or a different resource kind are dropped, so their resources fail closed
 * to the omission placeholder. A protocol-v8 `dataURIFrom` reference must name an earlier
 * outcome of the same kind that carried its own data URI.
 */
export function resolveResourceOutcomes(
  descriptors: readonly ExportResourceDescriptor[],
  outcomes: readonly ExportResourceOutcome[],
): Map<string, ResolvedResourceOutcome> {
  const kinds = new Map(descriptors.map((d) => [d.resourceID, d.kind])),
    counts = new Map<string, number>(),
    resolved = new Map<string, ResolvedResourceOutcome>();
  for (const o of outcomes) counts.set(o.resourceID, (counts.get(o.resourceID) ?? 0) + 1);
  for (const o of outcomes) {
    if (counts.get(o.resourceID) !== 1 || kinds.get(o.resourceID) !== o.kind) continue;
    const reason = o.reason ?? null,
      omitted: ResolvedResourceOutcome = { kind: o.kind, dataURI: null, reason, ownsDataURI: false };
    if (o.action !== "embed") {
      resolved.set(o.resourceID, omitted);
      continue;
    }
    if (o.dataURIFrom != null) {
      const src = resolved.get(o.dataURIFrom);
      resolved.set(
        o.resourceID,
        o.dataURI == null && src?.ownsDataURI && src.kind === o.kind
          ? { kind: o.kind, dataURI: src.dataURI, reason, ownsDataURI: false }
          : omitted,
      );
    } else {
      const uri = o.dataURI ?? "",
        valid = o.kind === "image" ? isStrictImageDataURI(uri) : isStrictFontDataURI(uri);
      resolved.set(o.resourceID, valid ? { kind: o.kind, dataURI: uri, reason, ownsDataURI: true } : omitted);
    }
  }
  return resolved;
}

export function buildStaticExportHTML(options: {
  bodyHTML: string;
  frozenTheme: FrozenExportTheme;
  styleText: string;
  title: string;
  allowedFontDataURIs?: ReadonlySet<string>;
  maximumUTF8Bytes?: number;
  styleAlreadySanitized?: boolean;
}): { html: string } | { failed: string } {
  const safeCSS = options.styleAlreadySanitized
    ? options.styleText
    : sanitizeStyleText(options.styleText, options.allowedFontDataURIs ?? new Set());
  const html = formatExportHTML(
    options.frozenTheme,
    options.title.trim() || "Untitled",
    safeCSS,
    options.bodyHTML,
  );
  const limit = Math.min(
    options.maximumUTF8Bytes ?? MAXIMUM_EXPORT_HTML_UTF8_BYTES,
    MAXIMUM_EXPORT_HTML_UTF8_BYTES,
  );
  return utf8ByteLength(html) > limit ? { failed: "html-too-large" } : { html };
}

export async function handleExportHTML(payload: ExportHTMLPayload, host: ExportHTMLHost): Promise<void> {
  const fail = (reason: string): void => {
    if (pendingExport?.exportID === payload.exportID && pendingExport.renderID === payload.renderID)
      pendingExport = null;
    host.postResult({
      exportID: payload.exportID,
      renderID: payload.renderID,
      state: { kind: "failed", reason },
    });
  };
  try {
    if (payload.renderID !== host.latestRenderID) return fail("stale-render");
    const blocked = isExportBlocked(host.previewRoot);
    if (blocked) return fail(blocked);
    if (payload.phase === "discovery") {
      flushCodeHighlights(host.previewRoot);
      const inlineCSS = Array.from(host.previewRoot.querySelectorAll("style"), (s) => s.textContent ?? "");
      const resources = [
        ...collectImageResources(host.previewRoot),
        ...collectFontResources(host.bundledStyleText ?? "", ...inlineCSS),
      ];
      pendingExport = {
        exportID: payload.exportID,
        renderID: payload.renderID,
        documentTitle: payload.documentTitle ?? null,
        finalizing: false,
        resources,
      };
      host.postResult({
        exportID: payload.exportID,
        renderID: payload.renderID,
        state: { kind: "resourcesNeeded", resources },
      });
      return;
    }
    const session = pendingExport;
    if (
      !session ||
      payload.phase !== "finalization" ||
      session.exportID !== payload.exportID ||
      session.renderID !== payload.renderID ||
      session.finalizing
    )
      return fail("invalid-finalization");
    session.finalizing = true;
    const superseded = () => pendingExport !== session,
      inert = host.previewRoot.ownerDocument.implementation.createHTMLDocument("");
    const clone = inert.importNode(host.previewRoot, true),
      images = Array.from(clone.querySelectorAll("img"));
    const discovered = session.resources.filter((d) => d.kind === "image");
    if (
      discovered.length !== images.length ||
      !discovered.every((d, i) => d.resourceID === `image-${i}` && d.src === exportImageSource(images[i]!))
    )
      return fail("resources-changed");
    const outcomes = resolveResourceOutcomes(session.resources, payload.resourceOutcomes);
    const fonts = embedFontSources(await host.collectStyleText(), session.resources, outcomes);
    if (superseded()) return fail("superseded");
    const safeCSS = sanitizeStyleText(fonts.css, fonts.allowedFontDataURIs),
      title = session.documentTitle?.trim() || firstHeadingText(clone);
    const frozenTheme = freezeExportTheme(host.documentTheme),
      limit = Math.min(
        host.maximumHTMLUTF8Bytes ?? MAXIMUM_EXPORT_HTML_UTF8_BYTES,
        MAXIMUM_EXPORT_HTML_UTF8_BYTES,
      );
    const shellBytes = utf8ByteLength(formatExportHTML(frozenTheme, title.trim() || "Untitled", safeCSS, ""));
    const slots = detachExportImages(images, outcomes, fonts.allowedFontDataURIs);
    sanitizeStaticClone(clone, fonts.allowedFontDataURIs);
    await decodeImageCandidates(slots, host.decodeImage ?? (async (uri) => isStrictImageDataURI(uri)));
    if (superseded()) return fail("superseded");
    // Measure the already-sanitized document so the budget and the final check agree.
    const budget = applySerializedImageBudget({
      clone,
      slots,
      limit,
      measure: (body) => {
        const n = shellBytes + utf8ByteLength(body);
        return n > limit ? null : n;
      },
    });
    if (budget.status === "base-too-large") return fail("html-too-large");
    await host.waitForFonts();
    if (superseded() || isExportBlocked(host.previewRoot))
      return fail(superseded() ? "superseded" : "became-unready");
    const decoded = new Set(slots.flatMap((s) => (s.decoded && s.candidate ? [s.candidate] : [])));
    if (!Array.from(clone.querySelectorAll("img")).every((img) => decoded.has(img)))
      return fail("image-undecoded");
    const built = buildStaticExportHTML({
      bodyHTML: clone.innerHTML,
      frozenTheme,
      styleText: safeCSS,
      title,
      allowedFontDataURIs: fonts.allowedFontDataURIs,
      maximumUTF8Bytes: limit,
      styleAlreadySanitized: true,
    });
    if ("failed" in built) return fail(built.failed);
    const frag = inert.createDocumentFragment();
    while (clone.firstChild) frag.appendChild(clone.firstChild);
    host.previewRoot.replaceChildren(frag);
    pendingExport = null;
    host.postResult({
      exportID: payload.exportID,
      renderID: payload.renderID,
      state: { kind: "ready", html: built.html },
    });
  } catch {
    fail("serialization-failed");
  }
}

const formatExportHTML = (
  theme: FrozenExportTheme,
  title: string,
  safeCSS: string,
  bodyHTML: string,
): string =>
  `<!DOCTYPE html>\n<html data-theme="${theme}">\n<head>\n<meta charset="utf-8">\n<meta http-equiv="Content-Security-Policy" content="${EXPORT_CSP}">\n<title>${escapeHtml(title)}</title>\n<style>${safeCSS}</style>\n</head>\n<body>\n<main id="preview-root">${bodyHTML}</main>\n</body>\n</html>\n`;
const firstHeadingText = (root: ParentNode): string =>
  Array.from(root.querySelectorAll("h1, h2, h3, h4, h5, h6"))
    .find((h) => !h.closest(".mdx-component-card"))
    ?.textContent?.trim() || "Untitled";
