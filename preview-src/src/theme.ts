export type ResolvedColorScheme = "dark" | "light";
export type MermaidThemeName = "dark" | "default";

export const ASCII_FROST_THEMES = [
  "ascii-frost",
  "ascii-frost-dark",
  "ascii-frost-light",
  "ascii-frost-static",
  "ascii-frost-dark-static",
  "ascii-frost-light-static",
] as const;

export function resolveColorScheme(
  theme: string,
  prefersDark: boolean,
): ResolvedColorScheme {
  switch (theme) {
    case "dark":
    case "ascii-frost-dark":
    case "ascii-frost-dark-static":
      return "dark";
    case "light":
    case "ascii-frost-light":
    case "ascii-frost-light-static":
      return "light";
    case "system":
    case "ascii-frost":
    case "ascii-frost-static":
    default:
      return prefersDark ? "dark" : "light";
  }
}

export function resolveMermaidTheme(
  theme: string,
  prefersDark: boolean,
): MermaidThemeName {
  return resolveColorScheme(theme, prefersDark) === "dark" ? "dark" : "default";
}
