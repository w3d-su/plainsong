import { isStrictImageDataURI, sanitizeCSSURLs, sanitizeStyleText } from "./css-sanitize";

export const EXPORT_IMAGE_PLACEHOLDER_LABEL = "Image unavailable in export";
export const EXPORT_IMAGE_SIZE_LIMIT_REASON = "Export image size limit";

const generatedSVGSelector = ".katex, .mermaid-rendered",
  svgNS = "http://www.w3.org/2000/svg";
const removedURLAttrs = new Set([
  "action",
  "archive",
  "background",
  "cite",
  "codebase",
  "dynsrc",
  "formaction",
  "icon",
  "longdesc",
  "lowsrc",
  "manifest",
  "ping",
  "poster",
  "srcset",
  "usemap",
  "xml:base",
]);
const cssSVGAttrs = new Set([
  "clip-path",
  "cursor",
  "fill",
  "filter",
  "marker-end",
  "marker-mid",
  "marker-start",
  "mask",
  "stroke",
]);

export function sanitizeStaticClone(root: HTMLElement, allowedFonts: ReadonlySet<string> = new Set()): void {
  root
    .querySelectorAll("script, iframe, frame, object, embed, applet, form, link, meta, base")
    .forEach((n) => n.remove());
  for (const svg of Array.from(root.querySelectorAll("svg")))
    if (!svg.closest(generatedSVGSelector)) svg.remove();
  for (const style of root.querySelectorAll("style"))
    style.textContent = sanitizeStyleText(style.textContent ?? "", allowedFonts);
  for (const cb of root.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')) {
    cb.disabled = true;
    cb.removeAttribute("data-task-checkbox");
  }
  for (const node of Array.from(root.querySelectorAll("*"))) {
    const isSVG = node.namespaceURI === svgNS;
    for (const attr of Array.from(node.attributes)) {
      const name = attr.name.toLowerCase();
      if (
        name.startsWith("on") ||
        removedURLAttrs.has(name) ||
        (name === "data" && node.tagName === "OBJECT")
      )
        node.removeAttribute(attr.name);
      else if (name === "style") node.setAttribute(attr.name, sanitizeStyleText(attr.value, allowedFonts));
      else if (isSVG && cssSVGAttrs.has(name)) {
        const cleaned = sanitizeCSSURLs(attr.value, allowedFonts);
        if (cleaned !== attr.value) node.setAttribute(attr.name, cleaned);
      } else if (
        (name === "href" || name === "xlink:href" || name === "src") &&
        !isRetainedURL(node, name, attr.value)
      )
        node.removeAttribute(attr.name);
    }
  }
  for (const img of Array.from(root.querySelectorAll("img"))) {
    if (!isStrictImageDataURI(img.getAttribute("src") ?? ""))
      img.replaceWith(placeholderElement(img, placeholderLabel(img, null)));
  }
}

function isRetainedURL(node: Element, name: string, value: string): boolean {
  const t = value.trim();
  if (node.tagName === "IMG" && name === "src") return isStrictImageDataURI(t);
  if (name !== "href" && name !== "xlink:href") return false;
  if (node.closest("svg") || t.startsWith("#"))
    return t.startsWith("#") && !t.startsWith("#//") && !t.includes("\\");
  try {
    const p = new URL(t).protocol;
    return p === "https:" || p === "http:" || p === "mailto:";
  } catch {
    return false;
  }
}

export const placeholderLabel = (img: HTMLImageElement, reason?: string | null): string =>
  reason === EXPORT_IMAGE_SIZE_LIMIT_REASON
    ? EXPORT_IMAGE_SIZE_LIMIT_REASON
    : img.getAttribute("alt")?.trim() || EXPORT_IMAGE_PLACEHOLDER_LABEL;

export function placeholderElement(owner: Element, label: string): HTMLSpanElement {
  const span = owner.ownerDocument.createElement("span");
  span.className = "export-image-placeholder";
  span.setAttribute("role", "img");
  span.setAttribute("aria-label", label);
  span.textContent = label;
  return span;
}
