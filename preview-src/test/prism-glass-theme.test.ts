import { describe, expect, it } from "vitest";
import css from "../src/styles/base.css?raw";

// The live preview of the Prism Glass editor theme is a transparent page over the
// editor's animated backdrop. These are the brightest (dark) and darkest (light) pixels
// that backdrop may render, rounded past what it does render. The Swift side holds the
// rendered backdrop to them (`PrismGlassContrastTests.previewDarkWorstBackground` and
// `previewLightWorstBackground` in EditorKit); move both together.
const DARK_WORST_GLASS = "#584466";
const LIGHT_WORST_GLASS = "#e0c8e8";

type RGBA = [number, number, number, number];

function parseColor(value: string): RGBA {
  const hex = /^#([0-9a-f]{6})$/iu.exec(value.trim());
  if (hex) {
    const n = Number.parseInt(hex[1], 16);
    return [(n >> 16) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255, 1];
  }
  const rgba = /^rgba\(\s*(\d+),\s*(\d+),\s*(\d+),\s*([\d.]+)\s*\)$/u.exec(value.trim());
  if (rgba) {
    return [Number(rgba[1]) / 255, Number(rgba[2]) / 255, Number(rgba[3]) / 255, Number(rgba[4])];
  }
  throw new Error(`Unsupported color ${value}`);
}

/** Source-over in gamma sRGB, as the web view composites. */
function over(top: RGBA, bottom: RGBA): RGBA {
  const alpha = top[3] + bottom[3] * (1 - top[3]);
  const channel = (index: number) => (top[index] * top[3] + bottom[index] * bottom[3] * (1 - top[3])) / alpha;
  return [channel(0), channel(1), channel(2), alpha];
}

function luminance([red, green, blue]: RGBA): number {
  const linear = (value: number) => (value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4);
  return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue);
}

function contrast(first: RGBA, second: RGBA): number {
  const [low, high] = [luminance(first), luminance(second)].sort((a, b) => a - b);
  return (high + 0.05) / (low + 0.05);
}

/** Custom properties of the first `:root[data-theme="prism-glass"]` block at or after `from`. */
function block(from: number): { properties: Map<string, string>; index: number } {
  const selector = ':root[data-theme="prism-glass"] {';
  const index = css.indexOf(selector, from);
  expect(index).toBeGreaterThanOrEqual(0);
  const body = css.slice(index + selector.length, css.indexOf("}", index));
  const properties = new Map<string, string>();
  for (const declaration of body.split(";")) {
    const match = /^\s*(--[\w-]+)\s*:\s*([\s\S]+?)\s*$/u.exec(declaration);
    if (match) properties.set(match[1], match[2].replace(/\s+/gu, " "));
  }
  return { properties, index };
}

const darkMedia = css.lastIndexOf("@media (prefers-color-scheme: dark)");
const light = block(0);
const dark = block(darkMedia);
const variants = [
  { name: "light", glass: parseColor(LIGHT_WORST_GLASS), properties: light.properties },
  { name: "dark", glass: parseColor(DARK_WORST_GLASS), properties: new Map([...light.properties, ...dark.properties]) },
];

describe("prism-glass preview theme", () => {
  it("lets the backdrop show through in both appearances", () => {
    expect(light.properties.get("--preview-bg")).toBe("transparent");
    expect(dark.properties.get("--preview-bg")).toBe("transparent");
  });

  it("overrides the generic dark palette, which also matches this theme", () => {
    const genericDark = css.indexOf(':root:not([data-theme="light"])');
    expect(genericDark).toBeGreaterThanOrEqual(0);
    expect(light.index).toBeLessThan(darkMedia);
    expect(dark.index).toBeGreaterThan(genericDark);
    const genericKeys = /:root:not\(\[data-theme="light"\]\) \{([^}]*)\}/u.exec(css)?.[1]
      .match(/--[\w-]+/gu) ?? [];
    expect(genericKeys.length).toBeGreaterThan(0);
    for (const key of genericKeys) {
      expect(dark.properties.has(key), key).toBe(true);
    }
  });

  it.each(variants)("keeps $name text readable on the glass", ({ name, glass, properties }) => {
    const color = (key: string) => parseColor(properties.get(key) ?? "");
    const surfaces: [string, RGBA][] = [
      ["glass", glass],
      ["code", over(color("--preview-code-bg"), glass)],
      ["stripe", over(color("--preview-stripe"), glass)],
    ];
    for (const [surface, background] of surfaces) {
      for (const key of ["--preview-fg", "--preview-muted", "--preview-heading", "--preview-accent"]) {
        expect(contrast(color(key), background), `${name} ${key} on ${surface}`).toBeGreaterThanOrEqual(4.5);
      }
    }
    const code = over(color("--preview-code-bg"), glass);
    for (const key of [...properties.keys()].filter((key) => key.startsWith("--hl-") && !key.endsWith("-bg"))) {
      expect(contrast(color(key), code), `${name} ${key} on code`).toBeGreaterThanOrEqual(4.5);
    }
    const caution = over(color("--preview-caution-bg"), glass);
    expect(contrast(color("--preview-caution-fg"), caution), `${name} caution`).toBeGreaterThanOrEqual(4.5);
  });
});
