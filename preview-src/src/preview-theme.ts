/** Mermaid bakes its palette into the SVG, so ASCII Glass uses the dark set. */
export function mermaidAppearanceForPreviewTheme(
  theme: string,
  systemIsDark: boolean,
): "light" | "dark" {
  if (theme === "light") return "light";
  if (theme === "dark" || theme === "ascii-glass") return "dark";
  return systemIsDark ? "dark" : "light";
}
