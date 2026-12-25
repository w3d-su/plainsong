import { type BridgeMessage, PROTOCOL_VERSION, postBridgeMessage } from "./bridge";
import { highlightCodeBlocks, registerHighlightLanguages } from "./code-highlight";
import { patchMarkdownSegments, patchPreviewRoot } from "./dom-patch";
import { collectPreviewStyleText, decodeExportImageDataURI, handleExportHTML, resetExportHTMLSession } from "./export-html";
import { measureExportPDFSpans } from "./export-pdf-measure";
import { rewriteImageSources } from "./images";
import { hydrateMathSlots, PreviewMathSlots } from "./math";
import { mdxErrorDetails } from "./mdx";
import { LazyMermaid, loadMermaidScript, MermaidRenderCoordinator, rerenderVisibleMermaidBlocks } from "./mermaid";
import { previewLineBreaks, scrollPreviewAnchor } from "./pipeline";
import { PreviewScrollIndex } from "./scroll-index";
import { type MarkdownDOMSegment, type PreviewRender, SegmentedRenderer } from "./segmented-render";

export { PROTOCOL_VERSION } from "./bridge";

declare const __PLAINSONG_BASE_CSS__: string;
declare const __PLAINSONG_KATEX_CSS__: string;

type ScrollOwner = "editor" | "preview" | "none";

const previewRoot = requirePreviewRoot();
const scrollIndex = new PreviewScrollIndex(previewRoot);
const parsingDocument = document.implementation.createHTMLDocument("");
const scrollAnchorOffset = 12;

let latestRenderID = -1;
let currentRenderedVersion = -1;
let currentRenderedID = -1;
let currentBaseDir: string | null = null;
let currentAssetRootID = "";
let currentAllowRemoteImages = false;

let claimedScrollOwner: ScrollOwner = "none";
let scrollOwnerDeadline = 0;
let smoothScrollTarget: { top: number; deadline: number } | undefined;
let scrollFrame: number | undefined;
let scrollAnchor: { position: number; top: number; offset: number } | undefined;
let layoutWidth: number | undefined;

let renderer: SegmentedRenderer | undefined;
let displayedSegments: MarkdownDOMSegment[] | undefined;
let displayedAllowRemoteImages = false;
let activeMermaidWork: Promise<void> = Promise.resolve();

const mermaid = new LazyMermaid(() => loadMermaidScript(document));
const mermaidRenderer = new MermaidRenderCoordinator(mermaid.render, mermaid.initialize);
const systemColorScheme: Pick<MediaQueryList, "matches"> & Partial<Pick<MediaQueryList, "addEventListener">> =
  globalThis.matchMedia?.("(prefers-color-scheme: dark)") ?? { matches: false };

registerHighlightLanguages();
initializeMermaid("system");

window.PlainsongBridge = { receive(message: BridgeMessage) { void receive(message); } };
window.PlainsongPreview = { PROTOCOL_VERSION, measureExportPDFSpans: () => measureExportPDFSpans(document) };

window.addEventListener("scroll", () => {
  if (scrollFrame !== undefined) return;
  scrollFrame = window.requestAnimationFrame(() => { scrollFrame = undefined; handlePreviewScroll(); });
}, { passive: true });

if (typeof ResizeObserver !== "undefined") {
  new ResizeObserver(([entry]) => {
    const width = entry?.contentRect.width;
    if (width === undefined || width === layoutWidth) return;
    const isReflow = layoutWidth !== undefined;
    layoutWidth = width;
    if (!isReflow || !scrollAnchor) return;
    const top = scrollIndex.topForLine(scrollAnchor.position);
    if (top === undefined || top === scrollAnchor.top) return;
    scrollAnchor.top = top;
    const target = Math.max(0, top + scrollAnchor.offset);
    if (target !== window.scrollY) placeScrollTop(target, false);
  }).observe(previewRoot);
}

previewRoot.addEventListener("click", (event) => {
  const target = event.target;
  if (!(target instanceof Element)) return;
  const checkbox = target.closest<HTMLInputElement>('input[data-task-checkbox="true"]');
  if (checkbox) {
    const line = sourceLineForElement(checkbox);
    if (line !== undefined) {
      postBridgeMessage({
        name: "checkboxToggled",
        payload: { line, checked: checkbox.checked, version: currentRenderedVersion, renderID: currentRenderedID },
      });
    }
    return;
  }
  const link = target.closest("a[href], a[xlink\\:href]"); // BUG-01
  if (!link) return;
  event.preventDefault();
  const href = link.getAttribute("href") ?? link.getAttribute("xlink:href") ?? "";
  if (href.startsWith("#")) { setScrollOwner("preview"); scrollPreviewAnchor(previewRoot, href); return; }
  postBridgeMessage({ name: "linkClicked", payload: { href } });
});

postBridgeMessage({ name: "ready", payload: { protocolVersion: PROTOCOL_VERSION } });

systemColorScheme.addEventListener?.("change", () => {
  if (initializeMermaid(document.documentElement.dataset.theme ?? "system")) {
    activeMermaidWork = activeMermaidWork.then(() => rerenderVisibleMermaidBlocks(previewRoot, mermaidRenderer));
  }
});

async function receive(message: BridgeMessage): Promise<void> {
  switch (message.name) {
    case "render": await render(message.payload); break;
    case "scrollToLine": scrollToLine(message.payload.line, message.payload.animated); break;
    case "setTheme": {
      const themeChanged = applyPreviewSettings(message.payload.theme, message.payload.allowRemoteImages);
      rewriteImageSources(previewRoot, currentBaseDir, currentAllowRemoteImages, currentAssetRootID);
      displayedAllowRemoteImages = currentAllowRemoteImages;
      if (themeChanged) {
        const work = rerenderVisibleMermaidBlocks(previewRoot, mermaidRenderer);
        activeMermaidWork = activeMermaidWork.then(() => work, () => work);
        await work;
      }
      break;
    }
    case "exportHTML": {
      const bundledCSS = exportBundledCSS();
      await handleExportHTML(message.payload, {
        previewRoot, latestRenderID, documentTheme: document.documentElement.dataset.theme ?? "system",
        bundledStyleText: bundledCSS, collectStyleText: () => collectPreviewStyleText(document, bundledCSS),
        waitForFonts: async () => { if (document.fonts?.ready) await document.fonts.ready; },
        decodeImage: decodeExportImageDataURI,
        postResult: (payload) => {
          if (payload.state.kind === "ready") displayedSegments = undefined;
          postBridgeMessage({ name: "exportHTMLResult", payload });
        },
      });
      break;
    }
  }
}

function exportBundledCSS(): string {
  const base = typeof __PLAINSONG_BASE_CSS__ === "string" ? __PLAINSONG_BASE_CSS__ : "";
  const katex = typeof __PLAINSONG_KATEX_CSS__ === "string" ? __PLAINSONG_KATEX_CSS__ : "";
  return !katex || !previewRoot.querySelector(".katex") ? base : base ? `${base}\n${katex}` : katex;
}

async function render(payload: Extract<BridgeMessage, { name: "render" }>["payload"]): Promise<void> {
  if (payload.renderID < latestRenderID) return;
  resetExportHTMLSession();
  latestRenderID = payload.renderID;
  const previousAllowRemote = currentAllowRemoteImages;
  const themeChanged = applyPreviewSettings(payload.theme, payload.allowRemoteImages);

  let next: PreviewRender;
  const slots = new PreviewMathSlots();
  try {
    const lineBreaks = previewLineBreaks(payload.lineBreaks);
    if (renderer?.fileKind !== payload.fileKind || renderer.lineBreaks !== lineBreaks) {
      renderer = new SegmentedRenderer(payload.fileKind, undefined, lineBreaks);
      displayedSegments = undefined;
      scrollAnchor = undefined;
    }
    next = await renderer.renderPreview(payload.text, slots);
  } catch (error) {
    if (payload.renderID < latestRenderID) return;
    if (currentAllowRemoteImages !== previousAllowRemote) { // BUG-08
      rewriteImageSources(previewRoot, currentBaseDir, currentAllowRemoteImages, currentAssetRootID);
      displayedAllowRemoteImages = currentAllowRemoteImages;
    }
    if (themeChanged) {
      const work = rerenderVisibleMermaidBlocks(previewRoot, mermaidRenderer);
      activeMermaidWork = activeMermaidWork.then(() => work, () => work);
      await work;
    }
    if (payload.fileKind === "mdx") showMdxErrorBanner(error);
    postBridgeMessage({ // BUG-09: never drop renderComplete
      name: "renderComplete",
      payload: { renderID: payload.renderID, version: payload.version, blockCount: previewRoot.childElementCount },
    });
    return;
  }

  if (payload.renderID < latestRenderID) return;

  const parse = (html: string): HTMLElement => {
    const root = parsingDocument.createElement("main");
    root.id = "preview-root";
    root.innerHTML = html;
    rewriteImageSources(root, payload.baseDir, currentAllowRemoteImages, payload.assetRootID);
    return root;
  };

  const documentSwitched = currentBaseDir !== payload.baseDir || currentAssetRootID !== payload.assetRootID;
  if (documentSwitched) scrollAnchor = undefined; // BUG-07
  clearMdxErrorBanner();

  const canPatch = Boolean(
    displayedSegments && next.segments && !documentSwitched &&
    displayedAllowRemoteImages === currentAllowRemoteImages && !themeChanged,
  );
  const seg = canPatch
    ? scrollIndex.withoutMutationTracking(() =>
        patchMarkdownSegments(
          previewRoot, displayedSegments!, next.segments!, parse, mermaidRenderer, slots,
          (stopLine, delta, hasMath) => scrollIndex.shiftCachedSuffixLines(stopLine, delta, hasMath),
        ),
      )
    : undefined;

  let mermaidPatch = seg?.mermaidPatch;
  if (seg?.patched) {
    if (seg.suffixDelta !== 0 && scrollAnchor) scrollAnchor.position = Math.max(1, scrollAnchor.position + seg.suffixDelta);
    scrollIndex.applyIncrementalPatch(seg.oldStartLine, seg.oldStopLine, seg.insertedElements, seg.changedNodes, seg.suffixDelta);
  } else if (next.segments && !previewRoot.hasChildNodes() && !next.hasMermaid) {
    const tpl = parsingDocument.createElement("template");
    tpl.innerHTML = next.html;
    rewriteImageSources(tpl.content, payload.baseDir, currentAllowRemoteImages, payload.assetRootID);
    hydrateMathSlots(tpl.content, slots);
    highlightCodeBlocks(tpl.content);
    previewRoot.appendChild(tpl.content);
  } else {
    mermaidPatch = patchPreviewRoot(previewRoot, parse(next.html), mermaidRenderer, slots);
    highlightCodeBlocks(previewRoot);
  }

  displayedSegments = next.segments;
  displayedAllowRemoteImages = currentAllowRemoteImages;
  currentRenderedID = payload.renderID;
  currentRenderedVersion = payload.version;
  currentBaseDir = payload.baseDir;
  currentAssetRootID = payload.assetRootID;

  if (mermaidPatch) {
    activeMermaidWork = activeMermaidWork.then(() => mermaidPatch, () => mermaidPatch);
    await mermaidPatch;
  }
  await activeMermaidWork; // BUG-16
  if (payload.renderID < latestRenderID) return;

  postBridgeMessage({
    name: "renderComplete",
    payload: { renderID: payload.renderID, version: payload.version, blockCount: previewRoot.childElementCount },
  });
}

function showMdxErrorBanner(error: unknown): void {
  previewRoot.classList.add("preview-stale");
  const details = mdxErrorDetails(error);
  let banner = previewRoot.querySelector<HTMLElement>(".mdx-error-banner");
  if (!banner) {
    banner = document.createElement("aside");
    banner.className = "mdx-error-banner";
    banner.setAttribute("role", "status");
    previewRoot.prepend(banner);
  }
  const title = document.createElement("strong");
  title.textContent = details.line === undefined ? "MDX syntax error" : `MDX syntax error on line ${details.line}`;
  const msg = document.createElement("span");
  msg.textContent = details.message;
  banner.replaceChildren(title, msg);
}

function clearMdxErrorBanner(): void {
  previewRoot.classList.remove("preview-stale");
  previewRoot.querySelector(".mdx-error-banner")?.remove();
}

function scrollToLine(line: number, animated: boolean): void {
  const top = scrollIndex.topForLine(line);
  if (top === undefined) return;
  const target = Math.max(0, top - scrollAnchorOffset);
  scrollAnchor = { position: line, top, offset: target - top };
  placeScrollTop(target, animated);
}

function placeScrollTop(top: number, animated: boolean): void {
  setScrollOwner("editor", animated ? 600 : 100);
  smoothScrollTarget = animated ? { top, deadline: nowMs() + 600 } : undefined;
  window.scrollTo({ top, behavior: animated ? "smooth" : "auto" });
}

function handlePreviewScroll(): void {
  if (smoothScrollTarget) {
    if (Math.abs(window.scrollY - smoothScrollTarget.top) <= 2 || nowMs() >= smoothScrollTarget.deadline) smoothScrollTarget = undefined;
    else return;
  }
  if (nowMs() < scrollOwnerDeadline && claimedScrollOwner === "editor") return;
  const pos = scrollIndex.positionAtTop(window.scrollY + scrollAnchorOffset);
  const top = pos === undefined ? undefined : scrollIndex.topForLine(pos);
  scrollAnchor = pos === undefined || top === undefined ? undefined : { position: pos, top, offset: window.scrollY - top };
  const topVisibleLine = window.scrollY <= 0 && scrollIndex.hasRenderedAnchors ? 1 : scrollIndex.lineAtTop(window.scrollY + 16);
  if (topVisibleLine === undefined) return;
  setScrollOwner("preview");
  postBridgeMessage({ name: "previewScrolled", payload: { topVisibleLine } });
}

const nowMs = (): number => (typeof performance !== "undefined" ? performance.now() : Date.now());
const setScrollOwner = (owner: ScrollOwner, durationMs = 100): void => { claimedScrollOwner = owner; scrollOwnerDeadline = nowMs() + durationMs; };

function sourceLineForElement(el: Element): number | undefined {
  const line = Number.parseInt(el.closest<HTMLElement>("[data-line]")?.dataset.line ?? "", 10);
  return Number.isFinite(line) ? line : undefined;
}

function applyPreviewSettings(theme: string, allowRemoteImages: boolean): boolean {
  document.documentElement.dataset.theme = theme;
  currentAllowRemoteImages = allowRemoteImages;
  return initializeMermaid(theme);
}

function requirePreviewRoot(): HTMLElement {
  const root = document.getElementById("preview-root");
  if (!root) throw new Error("Missing preview root");
  return root;
}

function initializeMermaid(theme: string): boolean {
  return mermaidRenderer.initializeTheme(theme === "dark" || theme === "light" ? theme : systemColorScheme.matches ? "dark" : "light");
}
