import { describe, expect, it } from "vitest";
import css from "../src/styles/ascii-glass.css?raw";

function styleSheet(): CSSStyleSheet {
  const style = document.createElement("style");
  style.textContent = css;
  document.head.append(style);
  const sheet = style.sheet as CSSStyleSheet;
  style.remove();
  return sheet;
}

/** Splits a selector list on its top-level commas, leaving `:is(a, b)` whole. */
function splitSelectorList(list: string): string[] {
  const parts: string[] = [];
  let depth = 0;
  let current = "";
  for (const character of list) {
    if (character === "(") depth += 1;
    if (character === ")") depth -= 1;
    if (character === "," && depth === 0) {
      parts.push(current.trim());
      current = "";
    } else {
      current += character;
    }
  }
  parts.push(current.trim());
  return parts;
}

function styleRules(rules: CSSRuleList): CSSStyleRule[] {
  return Array.from(rules).filter((rule): rule is CSSStyleRule => rule instanceof CSSStyleRule);
}

function mediaRules(rules: CSSRuleList): CSSMediaRule[] {
  return Array.from(rules).filter((rule): rule is CSSMediaRule => rule instanceof CSSMediaRule);
}

function selectorsOf(rules: CSSStyleRule[]): string[] {
  return rules.flatMap((rule) => splitSelectorList(rule.selectorText));
}

describe("ASCII Glass preview styles", () => {
  it("scope every rule to the theme, so other themes and exports are untouched", () => {
    const sheet = styleSheet();
    const all = selectorsOf([
      ...styleRules(sheet.cssRules),
      ...mediaRules(sheet.cssRules).flatMap((media) => styleRules(media.cssRules)),
    ]);
    expect(all.length).toBeGreaterThan(20);
    for (const selector of all) {
      expect(selector).toMatch(/^:root\[data-theme~="(ascii-glass|still)"\]/);
    }
  });

  it("stop their animations when the theme is still or motion is reduced", () => {
    const sheet = styleSheet();
    const rules = styleRules(sheet.cssRules);
    const animated = selectorsOf(
      rules.filter((rule) => /(^|;)\s*animation:\s*ascii-glass-/.test(rule.style.cssText)),
    );
    expect(animated.length).toBeGreaterThan(0);

    const still = selectorsOf(rules.filter((rule) => /(^|;)\s*animation:\s*none/.test(rule.style.cssText)));
    const reduced = selectorsOf(
      mediaRules(sheet.cssRules)
        .filter((media) => media.conditionText.includes("prefers-reduced-motion"))
        .flatMap((media) => styleRules(media.cssRules)),
    );

    for (const selector of animated) {
      const target = selector.replace(/^:root\[data-theme~="ascii-glass"\]\s*/, "");
      expect(still).toContain(`:root[data-theme~="still"] ${target}`);
      expect(reduced).toContain(selector);
    }
  });

  it("turn the page opaque and drop the glow under Increase Contrast", () => {
    const sheet = styleSheet();
    const contrast = mediaRules(sheet.cssRules).filter((media) =>
      media.conditionText.includes("prefers-contrast: more"),
    );
    const light = contrast.find((media) => !media.conditionText.includes("dark"));
    const dark = contrast.find((media) => media.conditionText.includes("prefers-color-scheme: dark"));
    const variable = (media: CSSMediaRule | undefined, name: string) =>
      styleRules(media?.cssRules ?? ({} as CSSRuleList))
        .find((rule) => rule.selectorText === ':root[data-theme~="ascii-glass"]')
        ?.style.getPropertyValue(name)
        .trim();

    expect(variable(light, "--preview-bg")).toBe("#ffffff");
    expect(variable(light, "--glass-glow")).toBe("transparent");
    expect(variable(dark, "--preview-bg")).toBe("#1e1e1e");
    const body = styleRules(light?.cssRules ?? ({} as CSSRuleList)).find(
      (rule) => rule.selectorText === ':root[data-theme~="ascii-glass"] body',
    );
    expect(body?.style.getPropertyValue("background")).toBe("var(--preview-bg)");
  });
});
