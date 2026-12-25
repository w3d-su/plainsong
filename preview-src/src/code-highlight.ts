import hljs from "highlight.js/lib/core";
import bash from "highlight.js/lib/languages/bash";
import css from "highlight.js/lib/languages/css";
import go from "highlight.js/lib/languages/go";
import javascript from "highlight.js/lib/languages/javascript";
import json from "highlight.js/lib/languages/json";
import markdown from "highlight.js/lib/languages/markdown";
import python from "highlight.js/lib/languages/python";
import rust from "highlight.js/lib/languages/rust";
import swift from "highlight.js/lib/languages/swift";
import typescript from "highlight.js/lib/languages/typescript";
import xml from "highlight.js/lib/languages/xml";
import yaml from "highlight.js/lib/languages/yaml";

// Bare fences past this threshold skip O(N^2) auto-detection and render as plain text.
export const AUTO_DETECT_MAX_LENGTH = 4_000;
const LAZY_HIGHLIGHT_THRESHOLD = 24;

let observer: IntersectionObserver | undefined;
const pendingElements = new Set<HTMLElement>();

function ensureObserver(): IntersectionObserver | undefined {
  if (typeof IntersectionObserver === "undefined") return undefined;
  observer ??= new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      const code = entry.target as HTMLElement;
      observer?.unobserve(code);
      pendingElements.delete(code);
      if (code.isConnected) highlightOne(code);
    }
  }, { rootMargin: "800px 0px" });
  return observer;
}

export function highlightOne(code: HTMLElement): void {
  if (code.classList.contains("language-mermaid") || code.dataset.highlighted) return;
  const lang = languageClass(code);
  code.dataset.plainsongLanguage = lang;
  if (lang === "" && (code.textContent?.length ?? 0) > AUTO_DETECT_MAX_LENGTH) {
    code.classList.add("hljs");
    code.dataset.highlighted = "yes";
    return;
  }
  hljs.highlightElement(code);
}

/** Highlights code blocks inside `root`. On huge live documents (>24 blocks in a browser
 * with IntersectionObserver), eagerly highlights the first viewport batch and defers offscreen
 * blocks until scrolled nearby (or synchronously flushed before HTML/PDF export). */
export function highlightCodeBlocks(root: ParentNode, eager = false): void {
  const blocks = root.querySelectorAll<HTMLElement>("pre code");
  const lazyObserver = !eager && blocks.length > LAZY_HIGHLIGHT_THRESHOLD ? ensureObserver() : undefined;
  let eagerRemaining = lazyObserver ? LAZY_HIGHLIGHT_THRESHOLD : blocks.length;
  for (const code of blocks) {
    if (code.classList.contains("language-mermaid") || code.dataset.highlighted) continue;
    if (eagerRemaining > 0) {
      eagerRemaining -= 1;
      highlightOne(code);
    } else if (lazyObserver) {
      pendingElements.add(code);
      lazyObserver.observe(code);
    } else {
      highlightOne(code);
    }
  }
}

/** Synchronously highlights every deferred code block (called before HTML/PDF export). */
export function flushCodeHighlights(root: ParentNode): void {
  for (const code of pendingElements) {
    observer?.unobserve(code);
    if (code.isConnected) highlightOne(code);
  }
  pendingElements.clear();
  highlightCodeBlocks(root, true);
}

export function registerHighlightLanguages(): void {
  hljs.registerLanguage("bash", bash);
  hljs.registerLanguage("css", css);
  hljs.registerLanguage("go", go);
  hljs.registerLanguage("javascript", javascript);
  hljs.registerLanguage("json", json);
  hljs.registerLanguage("markdown", markdown);
  hljs.registerLanguage("python", python);
  hljs.registerLanguage("rust", rust);
  hljs.registerLanguage("swift", swift);
  hljs.registerLanguage("typescript", typescript);
  hljs.registerLanguage("xml", xml);
  hljs.registerLanguage("yaml", yaml);
  hljs.registerAliases("mermaid", { languageName: "markdown" });
}

export function languageClass(code: Element): string {
  for (const name of code.classList) {
    if (name.startsWith("language-") || name.startsWith("lang-")) return name;
  }
  return "";
}
