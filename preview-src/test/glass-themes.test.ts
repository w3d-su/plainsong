import { describe, expect, it } from "vitest";
import css from "../src/styles/base.css?raw";

// The live preview of a glass editor theme is a transparent page over the editor's
// backdrop: a blur of what is behind the window, clipped to the theme's blur limit, under
// frosted glass. These are the brightest (dark) and darkest (light) pixels each backdrop
// may render with its film grain averaged, rounded past what it does render. The Swift
// side holds the rendered backdrops to them (`GlassContrastTests.previewWorstBackground`
// in EditorKit); move both together.
const WORST_GLASS: Record<string, { light: string; dark: string }> = {
  "glacier-glass": { light: "#cbcbcb", dark: "#585858" },
  "dusk-glass": { light: "#c7c7c7", dark: "#5a5a5a" },
  "frosted-glass": { light: "#cfcfcf", dark: "#3f3f3f" },
};
const THEMES = Object.keys(WORST_GLASS);
const SHARED = `:root:is(${THEMES.map((theme) => `[data-theme="${theme}"]`).join(", ")})`;

type RGBA = [number, number, number, number];

function parseColor(value: string): RGBA {
  const hex = /^#([0-9a-f]{6})$/iu.exec(value.trim());
  if (hex) {
    const n = Number.parseInt(hex[1]!, 16);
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
  const channel = (index: 0 | 1 | 2) =>
    (top[index] * top[3] + bottom[index] * bottom[3] * (1 - top[3])) / alpha;
  return [channel(0), channel(1), channel(2), alpha];
}

function luminance([red, green, blue]: RGBA): number {
  const linear = (value: number) => (value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4);
  return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue);
}

function contrast(first: RGBA, second: RGBA): number {
  const [low, high] = [luminance(first), luminance(second)].sort((a, b) => a - b) as [number, number];
  return (high + 0.05) / (low + 0.05);
}

/** Custom properties of the first block with `selector` at or after `from`. */
function block(selector: string, from: number): { properties: Map<string, string>; index: number } {
  const opening = `${selector} {`;
  const index = css.indexOf(opening, from);
  expect(index, selector).toBeGreaterThanOrEqual(0);
  const body = css.slice(index + opening.length, css.indexOf("}", index));
  const properties = new Map<string, string>();
  for (const declaration of body.split(";")) {
    const match = /^\s*(--[\w-]+)\s*:\s*([\s\S]+?)\s*$/u.exec(declaration);
    if (match) properties.set(match[1]!, match[2]!.replace(/\s+/gu, " "));
  }
  return { properties, index };
}

const darkMedia = css.lastIndexOf("@media (prefers-color-scheme: dark)");
const sharedLight = block(SHARED, 0);
const sharedDark = block(SHARED, darkMedia);

const variants = THEMES.flatMap((theme) => {
  const selector = `:root[data-theme="${theme}"]`;
  const light = block(selector, sharedLight.index);
  const dark = block(selector, darkMedia);
  const lightProperties = new Map([...sharedLight.properties, ...light.properties]);
  return [
    {
      theme,
      name: "light",
      index: light.index,
      glass: parseColor(WORST_GLASS[theme]!.light),
      properties: lightProperties,
    },
    {
      theme,
      name: "dark",
      index: dark.index,
      glass: parseColor(WORST_GLASS[theme]!.dark),
      properties: new Map([...lightProperties, ...sharedDark.properties, ...dark.properties]),
    },
  ];
});

describe("glass preview themes", () => {
  it("lets the backdrop show through in both appearances", () => {
    expect(sharedLight.properties.get("--preview-bg")).toBe("transparent");
    expect(sharedDark.properties.get("--preview-bg")).toBe("transparent");
    for (const { theme, name, properties } of variants) {
      expect(properties.get("--preview-bg"), `${theme} ${name}`).toBe("transparent");
    }
  });

  it("overrides the generic dark palette, which also matches these themes", () => {
    const genericDark = css.indexOf(':root:not([data-theme="light"])');
    expect(genericDark).toBeGreaterThanOrEqual(0);
    expect(sharedLight.index).toBeLessThan(darkMedia);
    expect(sharedDark.index).toBeGreaterThan(genericDark);
    const genericKeys =
      /:root:not\(\[data-theme="light"\]\) \{([^}]*)\}/u.exec(css)?.[1]!.match(/--[\w-]+/gu) ?? [];
    expect(genericKeys.length).toBeGreaterThan(0);
    for (const { theme, name, index } of variants.filter((variant) => variant.name === "dark")) {
      expect(index, theme).toBeGreaterThan(genericDark);
      const darkOnly = new Map([
        ...sharedDark.properties,
        ...block(`:root[data-theme="${theme}"]`, darkMedia).properties,
      ]);
      for (const key of genericKeys) {
        expect(darkOnly.has(key), `${theme} ${name} ${key}`).toBe(true);
      }
    }
  });

  it.each(variants)("keeps $theme $name text readable on the glass", ({ theme, name, glass, properties }) => {
    const color = (key: string) => parseColor(properties.get(key) ?? "");
    const surfaces: [string, RGBA][] = [
      ["glass", glass],
      ["code", over(color("--preview-code-bg"), glass)],
      ["stripe", over(color("--preview-stripe"), glass)],
    ];
    for (const [surface, background] of surfaces) {
      for (const key of ["--preview-fg", "--preview-muted", "--preview-heading", "--preview-accent"]) {
        expect(
          contrast(color(key), background),
          `${theme} ${name} ${key} on ${surface}`,
        ).toBeGreaterThanOrEqual(4.5);
      }
    }
    const code = over(color("--preview-code-bg"), glass);
    for (const key of [...properties.keys()].filter(
      (key) => key.startsWith("--hl-") && !key.endsWith("-bg"),
    )) {
      expect(contrast(color(key), code), `${theme} ${name} ${key} on code`).toBeGreaterThanOrEqual(4.5);
    }
    const caution = over(color("--preview-caution-bg"), glass);
    expect(
      contrast(color("--preview-caution-fg"), caution),
      `${theme} ${name} caution`,
    ).toBeGreaterThanOrEqual(4.5);
  });
});
