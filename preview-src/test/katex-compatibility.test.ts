import previewBundle from "../../App/Resources/preview/bundle.js?raw";
import katex from "katex";
import { describe, expect, it, vi } from "vitest";
import mermaidBundle from "../../App/Resources/preview/mermaid.js?raw";
import { MERMAID_SECURE_KEYS } from "../src/mermaid-renderer";
import { sanitizedMermaidNodes } from "../src/mermaid-sanitize";
import { renderMarkdown, renderMdx } from "../src/pipeline";

// The export script embeds the exact CSS also written to bundle.css.
// Vitest returns an empty string for a raw CSS import in this suite.
const bundledCSS = previewBundle;

describe("KaTeX 0.19.2 preview compatibility", () => {
  it("keeps MathML, aliases, layout markup and trust-fail behavior in both pipelines", async () => {
    expect(katex.version).toBe("0.19.2");
    const source = String.raw`Inline $\le \leq \R$ and $\vec{E}^2 + \frac{1}{2}$.

$$
\begin{aligned}
a &= b \\
b &= c
\end{aligned}
$$

Unsafe $\href{https://example.invalid}{link} + \htmlStyle{position:fixed}{x}$.`;

    for (const render of [renderMarkdown, renderMdx]) {
      const root = document.createElement("main");
      root.innerHTML = await render(source);

      expect(root.querySelectorAll(".katex")).toHaveLength(4);
      expect(root.querySelectorAll("math")).toHaveLength(4);
      expect(root.querySelectorAll("annotation[encoding='application/x-tex']")).toHaveLength(4);
      expect(root.querySelector(".katex-base")).not.toBeNull();
      expect(root.querySelector(".katex-strut")).not.toBeNull();
      expect(root.querySelector(".katex-sizing")).not.toBeNull();
      expect(root.querySelector(".katex-accent")).not.toBeNull();
      expect(root.querySelector(".katex-overlay")).not.toBeNull();
      expect(root.querySelector("a, img")).toBeNull();
      expect(root.querySelector("[style*='fixed']")).toBeNull();
      // The annotation always repeats the source, so read only the drawn formulas.
      const drawn = Array.from(root.querySelectorAll(".katex-html"), (html) => html.textContent).join("");
      expect(drawn).toContain("\\href");
      expect(drawn).toContain("\\htmlStyle");
    }
  });

  it("ships CSS selectors for the upgraded generated class names", () => {
    expect(bundledCSS).toContain(`.katex-version:after{content:"0.19.2"}`);
    for (const selector of [
      ".katex .katex-base",
      ".katex .katex-strut",
      ".katex .katex-sizing",
      ".katex .katex-accent",
      ".katex .katex-overlay",
      ".katex .katex-mathml",
    ]) {
      expect(bundledCSS, selector).toContain(selector);
    }
  });

  // WebKit has MathML, so the app's own settings draw labels as MathML alone. A diagram can still
  // ask for KaTeX's HTML with an init directive, and that needs the stylesheet's class names.
  it.each([
    { mode: "MathML", directive: "", htmlLabels: 0 },
    { mode: "HTML", directive: '%%{init: {"forceLegacyMathML": true}}%%\n', htmlLabels: 2 },
  ])("renders Mermaid math labels as $mode from the offline production script", async ({ directive, htmlLabels }) => {
    vi.stubGlobal("MathMLElement", Element);
    const oldGetBBox = Object.getOwnPropertyDescriptor(SVGElement.prototype, "getBBox");
    Object.defineProperty(SVGElement.prototype, "getBBox", {
      configurable: true,
      value: () => ({ x: 0, y: 0, width: 100, height: 30 }),
    });

    try {
      const api = new Function(`${mermaidBundle}\nreturn PlainsongMermaid.default;`)();
      api.initialize({
        startOnLoad: false,
        securityLevel: "strict",
        suppressErrorRendering: true,
        secure: MERMAID_SECURE_KEYS,
        theme: "default",
      });
      const { svg } = await api.render(
        "compatibility",
        directive + String.raw`flowchart TD
  A["$$x^2$$"] --> B["$$\\frac{1}{2}$$"]`,
      );
      const root = document.createElement("main");
      root.replaceChildren(...sanitizedMermaidNodes(svg));

      expect(root.querySelectorAll("math")).toHaveLength(2);
      expect(root.querySelector("mfrac")).not.toBeNull();
      expect(root.querySelectorAll(".katex-html .katex-base")).toHaveLength(htmlLabels);
      expect(root.querySelectorAll("script, img, foreignObject img")).toHaveLength(0);
    } finally {
      if (oldGetBBox) {
        Object.defineProperty(SVGElement.prototype, "getBBox", oldGetBBox);
      } else {
        Reflect.deleteProperty(SVGElement.prototype, "getBBox");
      }
      vi.unstubAllGlobals();
    }
  });
});
