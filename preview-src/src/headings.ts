export const headingIDPrefix = "plainsong-heading-";

export const headingSlug = (text: string): string =>
  text
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\p{M}\s_-]/gu, "")
    .replace(/[\s_-]+/gu, "-")
    .replace(/^-+|-+$/gu, "");

/** Hands out unique slugs in document order; a repeated base gets `-1`, `-2`, …. */
export class HeadingSlugAllocator {
  private readonly nextSuffix = new Map<string, number>();
  next(base: string): string {
    let slug = base,
      suffix = this.nextSuffix.get(base);
    if (suffix !== undefined) {
      do slug = `${base}-${suffix++}`;
      while (this.nextSuffix.has(slug));
      this.nextSuffix.set(base, suffix);
    }
    this.nextSuffix.set(slug, 1);
    return slug;
  }
}

/** Hash links stay entirely in the displayed preview, including missing/malformed targets. */
export function scrollPreviewAnchor(root: HTMLElement, href: string): boolean {
  if (!href.startsWith("#")) return false;
  let anchor: string;
  try {
    anchor = decodeURIComponent(href.slice(1));
  } catch {
    return true;
  }
  if (!anchor) {
    window.scrollTo({ top: 0, behavior: "auto" });
    return true;
  }
  for (const id of [anchor, headingIDPrefix + anchor, "user-content-" + anchor]) {
    const target = root.ownerDocument.getElementById(id);
    if (target && root.contains(target)) {
      target.scrollIntoView({ block: "start", behavior: "auto" });
      return true;
    }
  }
  return true;
}
