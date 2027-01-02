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
const languages = { bash, css, go, javascript, json, markdown, python, rust, swift, typescript, xml, yaml };

let observer: IntersectionObserver | undefined;
const pendingElements = new Set<HTMLElement>();

function ensureObserver(): IntersectionObserver | undefined {
  if (typeof IntersectionObserver === "undefined") return undefined;
  return (observer ??= new IntersectionObserver(
    (entries) => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        const code = entry.target as HTMLElement;
        observer?.unobserve(code);
        pendingElements.delete(code);
        if (code.isConnected) highlightOne(code);
      }
    },
    { rootMargin: "800px 0px" },
  ));
}

export function highlightOne(code: HTMLElement): void {
  if (code.classList.contains("language-mermaid") || code.dataset.highlighted) return;
  const lang = languageClass(code);
  code.dataset.plainsongLanguage = lang;
  if (lang === "" && (code.textContent?.length ?? 0) > AUTO_DETECT_MAX_LENGTH) {
    // Plain text with the highlighted block styling. The language class stays
    // empty so morphdom keeps this DOM while the source is unchanged.
    code.classList.add("hljs");
    code.dataset.highlighted = "yes";
    return;
  }
  hljs.highlightElement(code);
}

/** Highlights code blocks inside `root`, deferring offscreen blocks past 24 until scrolled nearby or flushed. */
export function highlightCodeBlocks(root: ParentNode, eager = false): void {
  const blocks = root.querySelectorAll<HTMLElement>("pre code");
  const lazy = !eager && blocks.length > LAZY_HIGHLIGHT_THRESHOLD ? ensureObserver() : undefined;
  let remaining = lazy ? LAZY_HIGHLIGHT_THRESHOLD : blocks.length;
  for (const code of blocks) {
    if (code.classList.contains("language-mermaid") || code.dataset.highlighted) continue;
    if (remaining > 0 || !lazy) {
      remaining -= 1;
      highlightOne(code);
    } else {
      pendingElements.add(code);
      lazy.observe(code);
    }
  }
}

/** Lets go of waiting blocks that a render removed from the page. */
export function forgetRemovedCodeBlocks(): void {
  for (const code of pendingElements) {
    if (code.isConnected) continue;
    observer?.unobserve(code);
    pendingElements.delete(code);
  }
}

export function flushCodeHighlights(root: ParentNode): void {
  for (const code of pendingElements) {
    observer?.unobserve(code);
    if (code.isConnected) highlightOne(code);
  }
  pendingElements.clear();
  highlightCodeBlocks(root, true);
}

export function registerHighlightLanguages(): void {
  for (const [name, fn] of Object.entries(languages)) hljs.registerLanguage(name, fn);
  hljs.registerAliases("mermaid", { languageName: "markdown" });
}

/** The `language-*` or `lang-*` class of a code element, or "" for a bare fence. */
export function languageClass(code: Element): string {
  for (const name of code.classList)
    if (name.startsWith("language-") || name.startsWith("lang-")) return name;
  return "";
}
