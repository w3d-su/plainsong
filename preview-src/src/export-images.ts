import type { ExportResourceDescriptor, ExportResourceKind } from "./bridge";
import { isStrictImageDataURI } from "./css-sanitize";
import {
  EXPORT_IMAGE_SIZE_LIMIT_REASON,
  placeholderElement,
  placeholderLabel,
  sanitizeStaticClone,
} from "./export-sanitize";

/** Resolves true only after the data URI fully decodes in this WebContent process. */
export type ExportImageDecoder = (dataURI: string) => Promise<boolean>;
export interface ResolvedResourceOutcome {
  kind: ExportResourceKind;
  dataURI: string | null;
  reason: string | null;
  ownsDataURI: boolean;
}
export interface ExportImageSlot {
  /** The placeholder currently standing in for the image in the static clone. */
  placeholder: HTMLSpanElement;
  /** A detached, sanitized image carrying its Swift-accepted data URI, or null. */
  candidate: HTMLImageElement | null;
  dataURI: string | null;
  decoded: boolean;
  fallbackLabel: string;
}

const encoder = new TextEncoder();
export const utf8ByteLength = (value: string): number => encoder.encode(value).length;

export const exportImageSource = (img: HTMLImageElement): string =>
  img.getAttribute("src") ?? img.dataset.plainsongBlockedSrc ?? img.dataset.plainsongOriginalSrc ?? "";
export const collectImageResources = (root: ParentNode): ExportResourceDescriptor[] =>
  Array.from(root.querySelectorAll("img"), (img, i) => ({
    resourceID: `image-${i}`,
    kind: "image" as const,
    src: exportImageSource(img),
  }));

/**
 * Replaces every image in the clone with a placeholder. Only an image whose own outcome
 * is a Swift-accepted embed becomes a candidate; an image with no valid outcome fails
 * closed. A candidate's placeholder already carries the size-limit label, so the base
 * measurement is exactly the document the budget produces when it rejects the image.
 */
export function detachExportImages(
  images: readonly HTMLImageElement[],
  outcomes: ReadonlyMap<string, ResolvedResourceOutcome>,
  allowedFonts: ReadonlySet<string>,
): ExportImageSlot[] {
  return images.map((image, i) => {
    const o = outcomes.get(`image-${i}`),
      dataURI = o?.kind === "image" ? o.dataURI : null,
      fallbackLabel = placeholderLabel(image, null);
    const placeholder = placeholderElement(
      image,
      dataURI ? EXPORT_IMAGE_SIZE_LIMIT_REASON : placeholderLabel(image, o?.reason),
    );
    image.replaceWith(placeholder);
    const slot: ExportImageSlot = {
      placeholder,
      candidate: null,
      dataURI: null,
      decoded: false,
      fallbackLabel,
    };
    if (dataURI && isStrictImageDataURI(dataURI)) {
      image.setAttribute("src", dataURI);
      const holder = image.ownerDocument.createElement("div");
      holder.append(image);
      sanitizeStaticClone(holder, allowedFonts);
      const kept =
        holder.childNodes.length === 1 &&
        holder.firstChild === image &&
        image.getAttribute("src") === dataURI;
      image.remove();
      if (kept) {
        slot.candidate = image;
        slot.dataURI = dataURI;
      } else replacePlaceholder(slot, fallbackLabel);
    } else if (dataURI) replacePlaceholder(slot, fallbackLabel);
    return slot;
  });
}

/**
 * D3 decode barrier: each distinct candidate data URI is decoded once. A candidate that
 * does not decode becomes its inert alt placeholder and export continues.
 */
export async function decodeImageCandidates(
  slots: readonly ExportImageSlot[],
  decode: ExportImageDecoder,
): Promise<void> {
  const results = new Map<string, Promise<boolean>>();
  await Promise.all(
    slots.map(async (slot) => {
      if (!slot.candidate || !slot.dataURI) return;
      const uri = slot.dataURI;
      let res = results.get(uri);
      if (!res) {
        res = Promise.resolve()
          .then(() => decode(uri))
          .catch(() => false);
        results.set(uri, res);
      }
      if ((await res) === true) slot.decoded = true;
      else {
        slot.candidate = null;
        slot.dataURI = null;
        replacePlaceholder(slot, slot.fallbackLabel);
      }
    }),
  );
}

/**
 * Measures the sanitized clone with every optional image as a placeholder, then admits
 * decoded candidates in stable document order while the final document stays within
 * `limit`. Nothing mutates the clone afterwards, so `byteLength` is the final HTML size.
 */
export function applySerializedImageBudget(options: {
  clone: HTMLElement;
  slots: readonly ExportImageSlot[];
  measure: (bodyHTML: string) => number | null;
  limit: number;
}): { status: "ok" | "base-too-large"; byteLength: number } {
  const baseLength = options.measure(options.clone.innerHTML);
  if (baseLength === null || baseLength > options.limit)
    return { status: "base-too-large", byteLength: baseLength ?? Number.POSITIVE_INFINITY };
  let used = baseLength;
  for (const slot of options.slots) {
    if (!slot.candidate || !slot.dataURI || !slot.decoded || !options.clone.contains(slot.placeholder))
      continue;
    slot.candidate.setAttribute("src", "");
    const delta =
      utf8ByteLength(slot.candidate.outerHTML) +
      slot.dataURI.length -
      utf8ByteLength(slot.placeholder.outerHTML);
    slot.candidate.setAttribute("src", slot.dataURI);
    if (used + delta > options.limit) continue;
    slot.placeholder.replaceWith(slot.candidate);
    used += delta;
  }
  return { status: "ok", byteLength: used };
}

/** Production decoder: WebKit must decode the exact data URI the static file embeds. */
export async function decodeExportImageDataURI(dataURI: string): Promise<boolean> {
  const img = new Image();
  img.src = dataURI;
  try {
    await img.decode();
  } catch {
    return false;
  }
  return img.naturalWidth > 0 && img.naturalHeight > 0;
}

function replacePlaceholder(slot: ExportImageSlot, label: string): void {
  const next = placeholderElement(slot.placeholder, label);
  slot.placeholder.replaceWith(next);
  slot.placeholder = next;
}
