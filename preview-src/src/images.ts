export type ImageSourcePolicy =
  | { action: "keep" }
  | { action: "rewrite"; src: string }
  | { action: "block"; reason: "empty" | "remote-disabled" | "unsupported-data-image" | "unsupported-scheme" };

const allowedDataImageMediaTypes = new Set(["image/gif", "image/jpeg", "image/png", "image/webp"]);

export function workspaceRelativeAssetPath(source: string, baseDir: string | null): string {
  const normalized = source.replaceAll("\\", "/");
  const combined = baseDir ? `${baseDir}/${normalized}` : normalized;
  const segments: string[] = [];
  for (const segment of combined.split("/")) {
    if (!segment || segment === ".") continue;
    if (segment === "..") {
      if (segments.length > 0 && segments[segments.length - 1] !== "..") segments.pop();
      else segments.push(segment);
    } else {
      segments.push(segment);
    }
  }
  return segments.join("/");
}

export function assetURLPath(relativePath: string): string {
  return relativePath
    .replace(/%(?![0-9a-fA-F]{2})/g, "%25")
    // Encode spaces, query/fragment delimiters, URL-authority chars, quotes, backticks,
    // C0 controls, and DEL so `new URL("asset://" + ...)` and Swift `URL(string:)` never fail.
    .replace(/[\u0000-\u0020\u007f"#?@:[\]<>^|`]/g, (ch) =>
      `%${ch.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`,
    );
}

export function isWorkspaceRelativeURL(value: string): boolean {
  return !/^(?:[a-z][a-z0-9+.-]*:|#|\/)/iu.test(value);
}

export function isAllowedDataImageSource(source: string): boolean {
  const trimmed = source.trim();
  if (!/^data:/iu.test(trimmed)) return false;
  const comma = trimmed.indexOf(",");
  if (comma === -1) return false;
  const mediaType = trimmed.slice(5, comma).trim().toLowerCase().split(";")[0] ?? "";
  return allowedDataImageMediaTypes.has(mediaType);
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
    const assetPath = workspaceRelativeAssetPath(trimmed, baseDir);
    if (!assetPath) return { action: "block", reason: "empty" };
    const rewritten = scopedAssetURL(`asset://${assetURLPath(assetPath)}`, assetRootID);
    return rewritten ? { action: "rewrite", src: rewritten } : { action: "block", reason: "unsupported-scheme" };
  }

  let protocol: string | null = null;
  try {
    protocol = new URL(trimmed).protocol.toLowerCase();
  } catch {
    return { action: "block", reason: "unsupported-scheme" };
  }

  switch (protocol) {
    case "asset:": {
      if (!assetRootID) return { action: "keep" };
      const scoped = scopedAssetURL(trimmed, assetRootID);
      return scoped ? { action: "rewrite", src: scoped } : { action: "block", reason: "unsupported-scheme" };
    }
    case "data:":
      return isAllowedDataImageSource(trimmed)
        ? { action: "keep" }
        : { action: "block", reason: "unsupported-data-image" };
    case "https:":
      return allowRemoteImages ? { action: "keep" } : { action: "block", reason: "remote-disabled" };
    default:
      return { action: "block", reason: "unsupported-scheme" };
  }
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
    if (policy.action === "keep") {
      image.src = source;
      delete image.dataset.plainsongBlockedSrc;
    } else if (policy.action === "rewrite") {
      image.src = policy.src;
      delete image.dataset.plainsongBlockedSrc;
    } else {
      image.removeAttribute("src");
      image.dataset.plainsongBlockedSrc = source;
    }
  }
  for (const source of root.querySelectorAll("picture > source")) source.remove();
}
