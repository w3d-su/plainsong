export type ImageSourcePolicy =
  | { action: "keep" }
  | { action: "rewrite"; src: string }
  | {
      action: "block";
      reason: "empty" | "remote-disabled" | "unsupported-data-image" | "unsupported-scheme";
    };

const allowedDataImageMediaTypes = new Set(["image/gif", "image/jpeg", "image/png", "image/webp"]);

export function workspaceRelativeAssetPath(source: string, baseDir: string | null): string {
  const norm = source.replaceAll("\\", "/"),
    segments: string[] = [];
  for (const seg of (baseDir ? `${baseDir}/${norm}` : norm).split("/")) {
    if (!seg || seg === ".") continue;
    if (seg === ".." && segments.length > 0 && segments[segments.length - 1] !== "..") segments.pop();
    else segments.push(seg);
  }
  return segments.join("/");
}

/** Fail-closed asset path encoding so `new URL("asset://" + ...)` and Swift `URL(string:)` never fail. */
export const assetURLPath = (relativePath: string): string =>
  relativePath
    .replace(/%(?![0-9a-fA-F]{2})/g, "%25")
    .replace(
      /[\u0000-\u0020\u007f"#?@:[\]<>^|`]/g,
      (ch) => `%${ch.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`,
    );

export const isWorkspaceRelativeURL = (value: string): boolean =>
  !/^(?:[a-z][a-z0-9+.-]*:|#|\/)/iu.test(value);

// Shared live-preview/export MIME policy; export checks the exact form, decoding and size itself.
export function isAllowedDataImageSource(source: string): boolean {
  const t = source.trim(),
    comma = /^data:/iu.test(t) ? t.indexOf(",") : -1;
  return (
    comma !== -1 && allowedDataImageMediaTypes.has(t.slice(5, comma).trim().toLowerCase().split(";")[0] ?? "")
  );
}

function scopedAssetURL(source: string, assetRootID: string): string | null {
  try {
    const url = new URL(source);
    if (!assetRootID) return source;
    url.searchParams.set("plainsong-root", assetRootID);
    return url.href;
  } catch {
    return null;
  }
}

export function imageSourcePolicy(
  source: string,
  baseDir: string | null,
  allowRemoteImages: boolean,
  assetRootID = "",
): ImageSourcePolicy {
  const trimmed = source.trim();
  if (!trimmed) return { action: "block", reason: "empty" };
  if (isWorkspaceRelativeURL(trimmed)) {
    // `.svg` is not special: a workspace image rewrites like a raster file.
    // `data:image/svg+xml` stays out of allowedDataImageMediaTypes.
    const assetPath = workspaceRelativeAssetPath(trimmed, baseDir);
    if (!assetPath) return { action: "block", reason: "empty" };
    const rewritten = scopedAssetURL(`asset://${assetURLPath(assetPath)}`, assetRootID);
    return rewritten
      ? { action: "rewrite", src: rewritten }
      : { action: "block", reason: "unsupported-scheme" };
  }
  let protocol: string;
  try {
    protocol = new URL(trimmed).protocol.toLowerCase();
  } catch {
    return { action: "block", reason: "unsupported-scheme" };
  }
  if (protocol === "asset:") {
    if (!assetRootID) return { action: "keep" };
    const scoped = scopedAssetURL(trimmed, assetRootID);
    return scoped ? { action: "rewrite", src: scoped } : { action: "block", reason: "unsupported-scheme" };
  }
  if (protocol === "data:")
    return isAllowedDataImageSource(trimmed)
      ? { action: "keep" }
      : { action: "block", reason: "unsupported-data-image" };
  if (protocol === "https:")
    return allowRemoteImages ? { action: "keep" } : { action: "block", reason: "remote-disabled" };
  return { action: "block", reason: "unsupported-scheme" };
}

export function rewriteImageSources(
  root: ParentNode,
  baseDir: string | null,
  allowRemoteImages: boolean,
  assetRootID = "",
): void {
  for (const image of root.querySelectorAll<HTMLImageElement>("img")) {
    image.removeAttribute("srcset");
    image.removeAttribute("sizes");
    const source = image.dataset.plainsongOriginalSrc ?? image.getAttribute("src");
    if (!source) continue;
    image.dataset.plainsongOriginalSrc = source;
    const policy = imageSourcePolicy(source, baseDir, allowRemoteImages, assetRootID);
    if (policy.action === "block") {
      image.removeAttribute("src");
      image.dataset.plainsongBlockedSrc = source;
    } else {
      image.src = policy.action === "rewrite" ? policy.src : source;
      delete image.dataset.plainsongBlockedSrc;
    }
  }
  // Only `img[src]` goes through the image policy, so no other candidate may load.
  for (const source of root.querySelectorAll("picture > source")) source.remove();
}
