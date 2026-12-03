import { afterEach, describe, expect, it, vi } from "vitest";
import bundleJS from "../../App/Resources/preview/bundle.js?raw";
import { type BridgeMessage, PROTOCOL_VERSION, type RenderPayload } from "../src/bridge";
import { buildStaticExportHTML, freezeExportTheme } from "../src/export-html";
import type { MermaidInitialization } from "../src/mermaid-renderer";
import {
  ASCII_FROST_THEMES,
  resolveColorScheme,
  resolveMermaidTheme,
} from "../src/theme";

// Vitest does not expose raw CSS files via `?raw`, so decode the exact
// `__PLAINSONG_BUNDLED_CSS__` template literal embedded into `bundle.js`.
function extractBundledPreviewCSS(source: string): string {
  const marker = "`/* Apple system palette.";
  const start = source.indexOf(marker);
  if (start < 0) throw new Error("missing embedded preview CSS in bundle.js");
  let result = "";
  for (let index = start + 1; index < source.length; index += 1) {
    const ch = source[index];
    if (ch === "`") break;
    if (ch === "\\" && index + 1 < source.length) {
      const next = source[index + 1];
      if (next === "u" && index + 5 < source.length) {
        result += String.fromCharCode(Number.parseInt(source.slice(index + 2, index + 6), 16));
        index += 5;
        continue;
      }
      result += next === "n" ? "\n" : next === "r" ? "\r" : next === "t" ? "\t" : next;
      index += 1;
      continue;
    }
    result += ch;
  }
  return result;
}

const bundleCSS = extractBundledPreviewCSS(bundleJS);
const asciiFrostStart = bundleCSS.indexOf("/* ASCII Frost preview theme:");
const katexStart = bundleCSS.indexOf("@font-face", asciiFrostStart);
const asciiFrostCSS = bundleCSS.slice(asciiFrostStart, katexStart);

function extractRuleBlock(css: string, selectorStart: string): string {
  const startIndex = css.indexOf(selectorStart);
  expect(startIndex, `missing rule ${selectorStart}`).toBeGreaterThanOrEqual(0);
  const openBrace = css.indexOf("{", startIndex);
  let depth = 0;
  for (let index = openBrace; index < css.length; index += 1) {
    if (css[index] === "{") depth += 1;
    else if (css[index] === "}") {
      depth -= 1;
      if (depth === 0) return css.slice(startIndex, index + 1);
    }
  }
  throw new Error(`unterminated CSS block for ${selectorStart}`);
}

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  delete window.PlainsongMermaid;
  delete document.documentElement.dataset.theme;
});

describe("ASCII Frost preview CSS & bundle", () => {
  it("bundles explicit selectors and tokens for all six ascii-frost data-theme variants", () => {
    expect(asciiFrostStart).toBeGreaterThan(0);
    expect(katexStart).toBeGreaterThan(asciiFrostStart);

    for (const theme of ASCII_FROST_THEMES) {
      expect(bundleCSS).toContain(`:root[data-theme="${theme}"]`);
    }

    // base.css dark media query must never clobber ascii-frost variants.
    expect(bundleCSS).toContain(':root:not([data-theme="light"]):not([data-theme^="ascii-frost"])');

    // Obsidian Ice dark tokens and Glacial Blueprint light tokens from the design spec.
    expect(bundleCSS).toContain("--preview-bg: #0a1017;");
    expect(bundleCSS).toContain("--preview-fg: #e6f1f5;");
    expect(bundleCSS).toContain("--preview-accent: #5eead4;");
    expect(bundleCSS).toContain("--preview-bg: #f1f7fa;");
    expect(bundleCSS).toContain("--preview-fg: #0f172a;");
    expect(bundleCSS).toContain("--preview-accent: #0f766e;");
  });

  it("styles fixed ambient backdrop layers without touching [data-line] layout", () => {
    const beforeBlock = extractRuleBlock(bundleCSS, ':root[data-theme^="ascii-frost"] body::before');
    const afterBlock = extractRuleBlock(bundleCSS, ':root[data-theme^="ascii-frost"] body::after');

    for (const block of [beforeBlock, afterBlock]) {
      expect(block).toContain("position: fixed;");
      expect(block).toContain("inset: 0;");
      expect(block).toContain("pointer-events: none;");
      expect(block).toContain("z-index: -1;");
    }

    expect(beforeBlock).toContain("animation: ascii-frost-drift 24s linear infinite;");
    expect(afterBlock).toContain("opacity: 0.035;");
    expect(afterBlock).toContain("animation: ascii-frost-sheen 14s ease-in-out infinite;");

    // Never put position: fixed or transform on [data-line] elements (breaks scroll sync).
    const asciiFrostSelectorsAndRules = asciiFrostCSS.replace(/\/\*[\s\S]*?\*\//g, "");
    expect(asciiFrostSelectorsAndRules).not.toContain("data-line");
    // Pure CSS gradients only so export font/asset scanners never see stray url() tokens.
    expect(asciiFrostSelectorsAndRules).not.toMatch(/url\s*\(/i);
  });

  it("styles headings, frosted cards, ASCII corners, blockquotes, and inline code", () => {
    expect(bundleCSS).toContain("backdrop-filter: blur(14px) saturate(135%);");
    expect(bundleCSS).toContain("border-bottom: 1px dashed var(--preview-separator);");
    expect(bundleCSS).toContain('content: "# ";');
    expect(bundleCSS).toContain('content: "## ";');
    expect(bundleCSS).toContain('content: "┌";');
    expect(bundleCSS).toContain('content: "┘";');
    expect(bundleCSS).toContain("border-left: 2px solid var(--preview-accent);");
    expect(bundleCSS).toContain("--preview-inline-code-bg");

    for (const selector of [
      ':root[data-theme^="ascii-frost"] #preview-root pre,',
      ':root[data-theme^="ascii-frost"] #preview-root table,',
      ':root[data-theme^="ascii-frost"] #preview-root .mdx-component-card,',
      ':root[data-theme^="ascii-frost"] #preview-root .mermaid-rendered,',
      ':root[data-theme^="ascii-frost"] #preview-root .plainsong-math-block {',
    ]) {
      expect(bundleCSS).toContain(selector);
    }
  });

  it("disables animations and transitions for -static themes, prefers-reduced-motion, and print", () => {
    const staticBlock = extractRuleBlock(bundleCSS, ':root[data-theme$="-static"],');
    expect(staticBlock).toContain("animation: none !important;");
    expect(staticBlock).toContain("transition: none !important;");

    const reducedMotionBlock = extractRuleBlock(bundleCSS, "@media (prefers-reduced-motion: reduce)");
    expect(reducedMotionBlock).toContain("animation: none !important;");
    expect(reducedMotionBlock).toContain("transition: none !important;");

    const printBlock = extractRuleBlock(bundleCSS, "@media print");
    expect(printBlock).toContain("animation: none !important;");
    expect(printBlock).toContain("transition: none !important;");
    expect(printBlock).toContain("backdrop-filter: none !important;");
    expect(printBlock).toContain("display: none !important;");
  });

  it("keeps bundle.js well under 1 MB and protocol version at 8", () => {
    expect(new TextEncoder().encode(bundleJS).length).toBeLessThan(1_000_000);
    expect(PROTOCOL_VERSION).toBe(8);
  });
});

describe("ASCII Frost Mermaid & export theme resolution", () => {
  it("resolves Mermaid dark/default/system themes for all six ascii-frost variants", () => {
    expect(resolveMermaidTheme("ascii-frost-dark", false)).toBe("dark");
    expect(resolveMermaidTheme("ascii-frost-dark", true)).toBe("dark");
    expect(resolveMermaidTheme("ascii-frost-dark-static", false)).toBe("dark");
    expect(resolveMermaidTheme("ascii-frost-dark-static", true)).toBe("dark");

    expect(resolveMermaidTheme("ascii-frost-light", false)).toBe("default");
    expect(resolveMermaidTheme("ascii-frost-light", true)).toBe("default");
    expect(resolveMermaidTheme("ascii-frost-light-static", false)).toBe("default");
    expect(resolveMermaidTheme("ascii-frost-light-static", true)).toBe("default");

    expect(resolveMermaidTheme("ascii-frost", false)).toBe("default");
    expect(resolveMermaidTheme("ascii-frost", true)).toBe("dark");
    expect(resolveMermaidTheme("ascii-frost-static", false)).toBe("default");
    expect(resolveMermaidTheme("ascii-frost-static", true)).toBe("dark");

    // Existing built-in themes keep identical behavior.
    expect(resolveColorScheme("dark", false)).toBe("dark");
    expect(resolveColorScheme("light", true)).toBe("light");
    expect(resolveColorScheme("system", true)).toBe("dark");
    expect(resolveColorScheme("system", false)).toBe("light");
  });

  it("freezes ascii-frost themes cleanly to static light or dark on HTML export", () => {
    vi.stubGlobal("matchMedia", () => ({ matches: false }));
    expect(freezeExportTheme("ascii-frost-dark")).toBe("dark");
    expect(freezeExportTheme("ascii-frost-dark-static")).toBe("dark");
    expect(freezeExportTheme("ascii-frost-light")).toBe("light");
    expect(freezeExportTheme("ascii-frost-light-static")).toBe("light");
    expect(freezeExportTheme("ascii-frost")).toBe("light");
    expect(freezeExportTheme("ascii-frost-static")).toBe("light");

    vi.stubGlobal("matchMedia", () => ({ matches: true }));
    expect(freezeExportTheme("ascii-frost")).toBe("dark");
    expect(freezeExportTheme("ascii-frost-static")).toBe("dark");
    expect(freezeExportTheme("ascii-frost-light")).toBe("light");
    expect(freezeExportTheme("ascii-frost-light-static")).toBe("light");

    const built = buildStaticExportHTML({
      bodyHTML: "<pre><code>const frost = true;</code></pre>",
      frozenTheme: freezeExportTheme("ascii-frost-dark"),
      styleText: bundleCSS,
      title: "Frost Export",
    });
    expect("html" in built).toBe(true);
    if (!("html" in built)) return;
    expect(built.html).toContain('<html data-theme="dark">');
    const exportedDoc = new DOMParser().parseFromString(built.html, "text/html");
    expect(exportedDoc.documentElement.dataset.theme).toBe("dark");
  });

  it("drives Mermaid initialization across all six ascii-frost variants and system changes", async () => {
    vi.resetModules();

    let prefersDark = false;
    const listeners: Array<() => void> = [];
    const mediaQueryList = {
      get matches() {
        return prefersDark;
      },
      addEventListener: (_event: string, listener: () => void) => {
        listeners.push(listener);
      },
    };
    vi.stubGlobal("matchMedia", () => mediaQueryList);

    const initializedThemes: Array<MermaidInitialization["theme"]> = [];
    const mermaidRender = vi.fn(async (id: string) => ({
      svg: `<svg xmlns="http://www.w3.org/2000/svg" data-render-id="${id}"></svg>`,
    }));
    window.PlainsongMermaid = {
      default: {
        initialize: (configuration: MermaidInitialization) => {
          initializedThemes.push(configuration.theme);
        },
        render: mermaidRender,
      },
    };

    const messages: BridgeMessage[] = [];
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = {
      messageHandlers: { bridge: { postMessage: (message) => messages.push(message) } },
    };

    await import("../src/index");

    const initialRender: RenderPayload = {
      renderID: 1,
      version: 0,
      fileKind: "md",
      text: "```mermaid\nflowchart TD\nA --> B\n```",
      baseDir: null,
      assetRootID: "root-a",
      theme: "ascii-frost-light",
      allowRemoteImages: false,
    };
    window.PlainsongBridge.receive({ name: "render", payload: initialRender });
    await vi.waitFor(() =>
      expect(messages.some((message) => message.name === "renderComplete")).toBe(true),
    );
    expect(document.documentElement.dataset.theme).toBe("ascii-frost-light");
    expect(initializedThemes).toEqual(["default"]);

    // Switching to ascii-frost-dark switches Mermaid to dark even while OS is light.
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "ascii-frost-dark", allowRemoteImages: false },
    });
    await vi.waitFor(() => expect(initializedThemes).toEqual(["default", "dark"]));
    expect(document.documentElement.dataset.theme).toBe("ascii-frost-dark");

    // Switching to ascii-frost-dark-static keeps Mermaid dark without redundant re-init.
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "ascii-frost-dark-static", allowRemoteImages: false },
    });
    expect(document.documentElement.dataset.theme).toBe("ascii-frost-dark-static");
    expect(initializedThemes).toEqual(["default", "dark"]);

    // Switching to ascii-frost-light-static flips Mermaid back to default.
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "ascii-frost-light-static", allowRemoteImages: false },
    });
    await vi.waitFor(() => expect(initializedThemes).toEqual(["default", "dark", "default"]));
    expect(document.documentElement.dataset.theme).toBe("ascii-frost-light-static");

    // Adaptive ascii-frost follows matchMedia and responds to live OS appearance changes.
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "ascii-frost", allowRemoteImages: false },
    });
    expect(document.documentElement.dataset.theme).toBe("ascii-frost");
    expect(initializedThemes).toEqual(["default", "dark", "default"]);

    prefersDark = true;
    for (const listener of listeners) listener();
    await vi.waitFor(() =>
      expect(initializedThemes).toEqual(["default", "dark", "default", "dark"]),
    );

    // Explicit ascii-frost-light stays default even while OS prefersDark is true.
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "ascii-frost-light", allowRemoteImages: false },
    });
    await vi.waitFor(() =>
      expect(initializedThemes).toEqual(["default", "dark", "default", "dark", "default"]),
    );

    // Adaptive ascii-frost-static picks up prefersDark = true immediately.
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "ascii-frost-static", allowRemoteImages: false },
    });
    await vi.waitFor(() =>
      expect(initializedThemes).toEqual([
        "default",
        "dark",
        "default",
        "dark",
        "default",
        "dark",
      ]),
    );
    expect(document.documentElement.dataset.theme).toBe("ascii-frost-static");
  });
});
