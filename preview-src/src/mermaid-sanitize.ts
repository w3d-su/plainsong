import { sanitizeCSSURLs, sanitizeStyleText } from "./css-sanitize";

const removedElements =
  "script,img,image,feImage,picture,source,video,audio,track,iframe,frame,frameset,object,embed,applet,form,input,button,select,textarea,label,link,meta,base,animate,animateColor,set,animateTransform,animateMotion,mpath,discard,font-face-uri";
const internalClasses = [
  "mermaid-rendered",
  "mermaid-pending",
  "mermaid-error",
  "mdx-error-banner",
  "preview-stale",
  "task-list-item",
  "contains-task-list",
  "export-image-placeholder",
];
const internalAttrs = new Set([
  "data-line",
  "data-line-end",
  "data-task-checkbox",
  "data-mermaid-source",
  "data-mermaid-ordinal",
  "data-mermaid-generation",
  "data-plainsong-original-src",
  "data-plainsong-blocked-src",
  "data-plainsong-language",
  "data-highlighted",
  "data-plainsong-math-slot",
  "ping",
  "background",
  "poster",
  "srcset",
  "xml:base",
  "action",
  "formaction",
  "manifest",
  "usemap",
  "archive",
  "codebase",
  "dynsrc",
  "lowsrc",
]);
const mermaidCSSOptions = { dropFontFace: true, blockedReplacement: "none", quoteFragments: false } as const;
const parseInert = (html: string): HTMLElement => {
  const doc = document.implementation.createHTMLDocument("");
  doc.body.innerHTML = html;
  return doc.body;
};

/** Drops every CSS construct that loads a resource. `url(#marker)` stays: Mermaid's arrow
 * heads and gradients use it. Names are read with escapes decoded, so `\75rl(` counts as `url(`. */
export const sanitizedMermaidCSS = (css: string): string =>
  sanitizeStyleText(css, undefined, mermaidCSSOptions);
/** Parses Mermaid's SVG in an inert document and returns the nodes that may be inserted. */
export const sanitizedMermaidNodes = (svg: string): Node[] =>
  Array.from(parseInert(sanitizeMermaidSVGString(svg)).childNodes);

export function sanitizeMermaidSVGString(svg: string): string {
  const body = parseInert(svg),
    localIDs = new Set<string>(),
    useGraph = new Map<string, string>();
  for (const el of body.querySelectorAll(removedElements)) el.remove();
  for (const el of body.querySelectorAll("[id]")) if (el.id) localIDs.add(el.id);
  for (const el of body.querySelectorAll("*")) {
    if (el.localName === "style") el.textContent = sanitizedMermaidCSS(el.textContent ?? "");
    el.classList.remove(...internalClasses);
    for (const { name, value } of Array.from(el.attributes)) {
      const low = name.toLowerCase();
      if (low.startsWith("on") || internalAttrs.has(low)) {
        el.removeAttribute(name);
        continue;
      }
      if (low === "href" || low === "xlink:href") {
        if (!isAllowedMermaidLink(el, value, localIDs, useGraph)) el.removeAttribute(name);
        continue;
      }
      let blocked = false;
      const cleaned = sanitizeCSSURLs(value, undefined, {
        ...mermaidCSSOptions,
        onBlocked: () => {
          blocked = true;
        },
      });
      if (blocked) el.removeAttribute(name);
      else if (cleaned !== value) el.setAttribute(name, cleaned);
    }
  }
  return body.innerHTML;
}

function isAllowedMermaidLink(
  el: Element,
  value: string,
  localIDs: ReadonlySet<string>,
  useGraph: Map<string, string>,
): boolean {
  const target = value.trim();
  if (!target.startsWith("#")) return el.localName === "a" && /^https?:/i.test(target);
  const id = target.slice(1);
  if (el.localName === "use") {
    if (!localIDs.has(id)) return false;
    const selfID = el.id || el.closest("[id]")?.id;
    if (selfID) {
      let cur: string | undefined = id;
      for (let depth = 0; depth < 16 && cur; depth += 1) {
        if (cur === selfID) return false;
        cur = useGraph.get(cur);
      }
      useGraph.set(selfID, id);
    }
  }
  return true;
}
