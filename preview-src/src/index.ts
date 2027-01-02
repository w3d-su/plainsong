import { type BridgeMessage, postBridgeMessage, PROTOCOL_VERSION } from "./bridge";
import { forgetRemovedCodeBlocks, highlightCodeBlocks, registerHighlightLanguages } from "./code-highlight";
import { patchMarkdownSegments, patchPreviewRoot } from "./dom-patch";
import { collectPreviewStyleText, handleExportHTML, resetExportHTMLSession } from "./export-html";
import { decodeExportImageDataURI } from "./export-images";
import { measureExportPDFSpans } from "./export-pdf-measure";
import { scrollPreviewAnchor } from "./headings";
import { rewriteImageSources } from "./images";
import { previewLineBreaks } from "./line-breaks";
import { hydrateMathSlots, PreviewMathSlots } from "./math";
import { mdxErrorDetails } from "./mdx";
import { LazyMermaid, loadMermaidScript, MermaidRenderCoordinator } from "./mermaid";
import { rerenderVisibleMermaidBlocks } from "./mermaid-dom";
import { PreviewScrollIndex } from "./scroll-index";
import type { MarkdownDOMSegment, PreviewRender } from "./segment-assembly";
import { SegmentedRenderer } from "./segmented-render";

export { PROTOCOL_VERSION } from "./bridge";
export { measureExportPDFSpans } from "./export-pdf-measure";

declare const __PLAINSONG_BASE_CSS__: string;
declare const __PLAINSONG_KATEX_CSS__: string;
type ScrollOwner = "editor" | "preview" | "none";

const previewRoot: HTMLElement = (() => {
  const el = document.getElementById("preview-root");
  if (!el) throw new Error("Missing preview root");
  return el;
})();
const scrollIndex = new PreviewScrollIndex(previewRoot),
  parsingDocument = document.implementation.createHTMLDocument(""),
  scrollAnchorOffset = 12;

// Drop-ordering key. Monotonic across document switches, unlike `version` which
// resets per document — using `version` here stranded the preview on the previous
// file after editing it then switching to a freshly opened (lower-version) file.
let latestRenderID = -1,
  currentRenderedVersion = -1,
  currentRenderedID = -1,
  currentBaseDir: string | null = null,
  currentAssetRootID = "",
  currentAllowRemoteImages = false;
let claimedScrollOwner: ScrollOwner = "none",
  scrollOwnerDeadline = 0,
  smoothScrollTarget: { top: number; deadline: number } | undefined;
let scrollFrame: number | undefined,
  layoutWidth: number | undefined,
  scrollAnchor: { position: number; top: number; offset: number } | undefined;
// Reuses the HTML of unchanged segments between renders (segmented-render.ts). Its cache holds
// the last rendered document only, so a change of file kind starts a new one rather than
// keeping the other kind's last document alive.
let renderer: SegmentedRenderer | undefined,
  displayedSegments: MarkdownDOMSegment[] | undefined,
  displayedAllowRemoteImages = false;
let activeMermaidWork: Promise<void> = Promise.resolve();

const mermaid = new LazyMermaid(() => loadMermaidScript(document));
const mermaidRenderer = new MermaidRenderCoordinator(mermaid.render, mermaid.initialize);
const systemColorScheme: Pick<MediaQueryList, "matches"> & Partial<Pick<MediaQueryList, "addEventListener">> =
  globalThis.matchMedia?.("(prefers-color-scheme: dark)") ?? { matches: false };

const nowMs = (): number => (typeof performance !== "undefined" ? performance.now() : Date.now());
const setScrollOwner = (owner: ScrollOwner, durationMs = 100): void => {
  claimedScrollOwner = owner;
  scrollOwnerDeadline = nowMs() + durationMs;
};
const chainMermaid = (work: Promise<void>): Promise<void> => {
  activeMermaidWork = activeMermaidWork.then(
    () => work,
    () => work,
  );
  return work;
};
const rerenderMermaid = (): Promise<void> =>
  chainMermaid(rerenderVisibleMermaidBlocks(previewRoot, mermaidRenderer));
const refreshImages = (): void => {
  rewriteImageSources(previewRoot, currentBaseDir, currentAllowRemoteImages, currentAssetRootID);
  displayedAllowRemoteImages = currentAllowRemoteImages;
};
const initializeMermaid = (theme: string): boolean =>
  mermaidRenderer.initializeTheme(
    theme === "dark" || theme === "light" ? theme : systemColorScheme.matches ? "dark" : "light",
  );
const applyPreviewSettings = (theme: string, allowRemoteImages: boolean): boolean => {
  document.documentElement.dataset.theme = theme;
  currentAllowRemoteImages = allowRemoteImages;
  return initializeMermaid(theme);
};
const postRenderComplete = (renderID: number, version: number): void =>
  postBridgeMessage({
    name: "renderComplete",
    payload: { renderID, version, blockCount: previewRoot.childElementCount },
  });

registerHighlightLanguages();
initializeMermaid("system");

window.PlainsongBridge = {
  receive(message: BridgeMessage) {
    void receive(message);
  },
};
const previewGlobals = { PROTOCOL_VERSION, measureExportPDFSpans: () => measureExportPDFSpans(document) };
window.PlainsongPreview = previewGlobals;
window.addEventListener(
  "scroll",
  () => {
    if (scrollFrame === undefined)
      scrollFrame = window.requestAnimationFrame(() => {
        scrollFrame = undefined;
        handlePreviewScroll();
      });
  },
  { passive: true },
);

// Resize callbacks run after layout and before paint, so the re-anchored scroll
// position is what the next frame shows. (jsdom has no ResizeObserver.)
if (typeof ResizeObserver !== "undefined") {
  new ResizeObserver(([entry]) => {
    const width = entry?.contentRect.width;
    if (width === undefined || width === layoutWidth) return;
    const isReflow = layoutWidth !== undefined;
    layoutWidth = width;
    if (!isReflow || !scrollAnchor) return;
    const top = scrollIndex.topForLine(scrollAnchor.position);
    // A width notification alone does not prove that the anchored content reflowed.
    // In particular, never round-trip an unchanged layout through window.scrollTo.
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
    // The browser toggles before dispatching click. Send that intent, but let
    // only a source render commit it: a refused edit produces no new render.
    event.preventDefault();
    const line = Number.parseInt(checkbox.closest<HTMLElement>("[data-line]")?.dataset.line ?? "", 10);
    if (Number.isFinite(line))
      postBridgeMessage({
        name: "checkboxToggled",
        payload: {
          line,
          checked: checkbox.checked,
          version: currentRenderedVersion,
          renderID: currentRenderedID,
        },
      });
    return;
  }
  // BUG-01: a diagram's link has `xlink:href`, which WebKit's selectors do not match by that name.
  const link = target.closest("a"),
    href = link?.getAttribute("href") ?? link?.getAttribute("xlink:href");
  if (href == null) return;
  event.preventDefault();
  if (href.startsWith("#")) {
    setScrollOwner("preview");
    scrollPreviewAnchor(previewRoot, href);
    return;
  }
  postBridgeMessage({ name: "linkClicked", payload: { href } });
});

postBridgeMessage({ name: "ready", payload: { protocolVersion: PROTOCOL_VERSION } });
systemColorScheme.addEventListener?.("change", () => {
  if (initializeMermaid(document.documentElement.dataset.theme ?? "system")) void rerenderMermaid();
});

async function receive(message: BridgeMessage): Promise<void> {
  if (message.name === "render") {
    await render(message.payload);
    return;
  }
  if (message.name === "scrollToLine") {
    scrollToLine(message.payload.line, message.payload.animated);
    return;
  }
  if (message.name === "setTheme") {
    const themeChanged = applyPreviewSettings(message.payload.theme, message.payload.allowRemoteImages);
    refreshImages();
    if (themeChanged) await rerenderMermaid();
    return;
  }
  if (message.name !== "exportHTML") return;
  const bundledCSS = exportBundledCSS();
  await handleExportHTML(message.payload, {
    previewRoot,
    latestRenderID,
    documentTheme: document.documentElement.dataset.theme ?? "system",
    bundledStyleText: bundledCSS,
    collectStyleText: () => collectPreviewStyleText(document, bundledCSS),
    waitForFonts: async () => {
      if (document.fonts?.ready) await document.fonts.ready;
    },
    decodeImage: decodeExportImageDataURI,
    postResult: (payload) => {
      if (payload.state.kind === "ready") displayedSegments = undefined;
      postBridgeMessage({ name: "exportHTMLResult", payload });
    },
  });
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
  const previousAllowRemote = currentAllowRemoteImages,
    themeChanged = applyPreviewSettings(payload.theme, payload.allowRemoteImages);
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
    if (currentAllowRemoteImages !== previousAllowRemote) refreshImages(); // BUG-08
    if (themeChanged) await rerenderMermaid();
    if (payload.fileKind === "mdx") showMdxErrorBanner(error);
    else previewRoot.dataset.renderFailed = "";
    postRenderComplete(payload.renderID, payload.version); // BUG-09: never drop renderComplete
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
  previewRoot.classList.remove("preview-stale");
  delete previewRoot.dataset.renderFailed;
  previewRoot.querySelector(".mdx-error-banner")?.remove();

  const canPatch = Boolean(
    displayedSegments &&
    next.segments &&
    !documentSwitched &&
    displayedAllowRemoteImages === currentAllowRemoteImages &&
    !themeChanged,
  );
  const seg = canPatch
    ? scrollIndex.withoutMutationTracking(() =>
        patchMarkdownSegments(
          previewRoot,
          displayedSegments!,
          next.segments!,
          parse,
          mermaidRenderer,
          slots,
          (stopLine, delta, hasMath) => scrollIndex.shiftCachedSuffixLines(stopLine, delta, hasMath),
        ),
      )
    : undefined;

  let mermaidPatch = seg?.mermaidPatch;
  if (seg?.patched) {
    if (seg.linesInOrder)
      scrollIndex.applyIncrementalPatch(
        seg.oldStartLine,
        seg.oldStopLine,
        seg.insertedElements,
        seg.changedNodes,
        seg.suffixDelta,
      );
    else scrollIndex.invalidate();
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

  forgetRemovedCodeBlocks();
  displayedSegments = next.segments;
  displayedAllowRemoteImages = currentAllowRemoteImages;
  // The checkbox provenance changes with the DOM, before asynchronous diagrams settle.
  currentRenderedID = payload.renderID;
  currentRenderedVersion = payload.version;
  currentBaseDir = payload.baseDir;
  currentAssetRootID = payload.assetRootID;
  if (mermaidPatch) await chainMermaid(mermaidPatch);
  // BUG-16: a theme change or an earlier render may still be drawing this document's diagrams.
  if (previewRoot.querySelector(".mermaid-pending")) await activeMermaidWork;
  if (payload.renderID < latestRenderID) return;
  postRenderComplete(payload.renderID, payload.version);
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
  const title = document.createElement("strong"),
    msg = document.createElement("span");
  title.textContent =
    details.line === undefined ? "MDX syntax error" : `MDX syntax error on line ${details.line}`;
  msg.textContent = details.message;
  banner.replaceChildren(title, msg);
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
    if (Math.abs(window.scrollY - smoothScrollTarget.top) <= 2 || nowMs() >= smoothScrollTarget.deadline)
      smoothScrollTarget = undefined;
    else return;
  }
  if (nowMs() < scrollOwnerDeadline && claimedScrollOwner === "editor") return;
  const pos = scrollIndex.positionAtTop(window.scrollY + scrollAnchorOffset),
    top = pos === undefined ? undefined : scrollIndex.topForLine(pos);
  scrollAnchor =
    pos === undefined || top === undefined ? undefined : { position: pos, top, offset: window.scrollY - top };
  const topVisibleLine =
    window.scrollY <= 0 && scrollIndex.hasRenderedAnchors ? 1 : scrollIndex.lineAtTop(window.scrollY + 16);
  if (topVisibleLine === undefined) return;
  setScrollOwner("preview");
  postBridgeMessage({ name: "previewScrolled", payload: { topVisibleLine } });
}
