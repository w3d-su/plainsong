import { describe, expect, it } from "vitest";
import { mermaidAppearanceForPreviewTheme } from "../src/preview-theme";

describe("mermaidAppearanceForPreviewTheme", () => {
  it("keeps explicit light and dark", () => {
    expect(mermaidAppearanceForPreviewTheme("light", true)).toBe("light");
    expect(mermaidAppearanceForPreviewTheme("dark", false)).toBe("dark");
  });

  it("draws ASCII Glass diagrams with the dark palette", () => {
    expect(mermaidAppearanceForPreviewTheme("ascii-glass", false)).toBe("dark");
  });

  it("follows the system for the default theme", () => {
    expect(mermaidAppearanceForPreviewTheme("system", true)).toBe("dark");
    expect(mermaidAppearanceForPreviewTheme("system", false)).toBe("light");
  });
});

