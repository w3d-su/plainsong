import { afterEach, describe, expect, it, vi } from "vitest";
import type { BridgeMessage, RenderPayload } from "../src/bridge";
import { sanitizeStyleText } from "../src/css-sanitize";
import { collectPreviewStyleText, isExportBlocked } from "../src/export-html";
import { measureExportPDFSpans } from "../src/export-pdf-measure";
import { imageSourcePolicy } from "../src/images";
import { MermaidRenderCoordinator } from "../src/mermaid";
import { prepareMermaidBlocks } from "../src/mermaid-dom";
import { sanitizedMermaidCSS, sanitizedMermaidNodes } from "../src/mermaid-sanitize";
import { renderMdx } from "../src/pipeline";
import { PreviewScrollIndex } from "../src/scroll-index";

afterEach(() => vi.restoreAllMocks());

describe("overhaul JS bug regressions", () => {
  it("BUG-01: blocks @im@font-face{}port reconstitution, preserves quoted fragments, strips dangerous SVG elements/attrs, scopes <use>", () => {
    const bypass = sanitizedMermaidCSS(
      '@im@font-face{}port "https://evil.example/a.css"; .ok{fill:url("#arrow")}',
    );
    expect(bypass).not.toMatch(/@import/i);
    expect(bypass).toContain("url(#arrow)");

    const host = document.createElement("div");
    host.replaceChildren(
      ...sanitizedMermaidNodes(
        '<svg><defs><path id="a" d="M0 0"/><use id="c1" href="#c2"/><use id="c2" href="#c1"/></defs>' +
          '<path marker-end=\'url("#a")\' ping="https://evil.example" poster="https://evil.example" ' +
          'background="https://evil.example" srcset="https://evil.example" xml:base="https://evil.example" ' +
          'data-plainsong-math-slot="0"/>' +
          '<use href="#a"/><use href="#outside"/><animateColor/><mpath/><discard/><font-face-uri/><applet/><frame/><frameset/></svg>',
      ),
    );
    expect(
      host.querySelector("animateColor, mpath, discard, font-face-uri, applet, frame, frameset"),
    ).toBeNull();
    const path = host.querySelector("path[marker-end]")!;
    expect(path.getAttribute("marker-end")).toBe("url(#a)");
    for (const bad of ["ping", "poster", "background", "srcset", "xml:base", "data-plainsong-math-slot"]) {
      expect(path.hasAttribute(bad), bad).toBe(false);
    }
    const uses = Array.from(host.querySelectorAll("use"));
    expect(uses.map((u) => u.getAttribute("href"))).toEqual(["#c2", null, "#a", null]);
  });

  it("BUG-01: intercepts SVG <a xlink:href> clicks in preview root", async () => {
    vi.resetModules();
    const messages: BridgeMessage[] = [];
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = { messageHandlers: { bridge: { postMessage: (m) => messages.push(m) } } };
    await import("../src/index");
    const root = document.getElementById("preview-root")!;
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const anchor = document.createElementNS("http://www.w3.org/2000/svg", "a");
    anchor.setAttributeNS("http://www.w3.org/1999/xlink", "xlink:href", "https://example.com/svg");
    svg.append(anchor);
    root.append(svg);
    anchor.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
    expect(messages.at(-1)).toEqual({ name: "linkClicked", payload: { href: "https://example.com/svg" } });
  });

  it("BUG-02: encodes C0 controls/DEL/quotes/backticks in assetURLPath and fails closed on empty/bad URLs", () => {
    for (const bad of [".", "./", ""]) {
      expect(imageSourcePolicy(bad, null, false, "root-1")).toEqual({ action: "block", reason: "empty" });
    }
    for (const weird of ["foo\u0000bar/a.png", 'a"b/c.png', "a`b/c.png", "a\u007fb/c.png"]) {
      const policy = imageSourcePolicy(weird, null, false, "root-1");
      expect(policy.action).toBe("rewrite");
      if (policy.action === "rewrite") {
        expect(() => new URL(policy.src)).not.toThrow();
        expect(policy.src).toContain("plainsong-root=root-1");
      }
    }
    expect(imageSourcePolicy("https://[::1", null, true, "root-1")).toEqual({
      action: "block",
      reason: "unsupported-scheme",
    });
  });

  it("BUG-04 & BUG-13: strips authored internal classes, keeps authored MathML inert, and requires ESTree Literal for JSX string expressions", async () => {
    const html = await renderMdx(
      '<code className="math-inline">x^2</code>\n\n' +
        '<div className="katex export-image-placeholder">plain</div>\n\n' +
        '<a href={"https://a.example" + "/b"}>concat</a>\n\n' +
        '<a href={"https://ok.example"}>literal</a>\n\n' +
        '<math altimg="https://evil.example/a.png"><mi>x</mi></math>',
    );
    expect(html).not.toContain("plainsong-math-");
    expect(html).not.toContain('class="katex');
    expect(html).not.toContain("export-image-placeholder");
    expect(html).toContain("<math><mi>x</mi></math>");
    expect(html).not.toContain("https://a.example");
    expect(html).toContain('href="https://ok.example"');
  });

  it("BUG-05: PreviewScrollIndex recovers after querying while all anchors are unrendered (offsetParent === null)", () => {
    document.body.innerHTML = '<main id="preview-root"><p data-line="5">a</p><p data-line="10">b</p></main>';
    const root = document.getElementById("preview-root")!;
    let visible = false;
    vi.spyOn(HTMLElement.prototype, "offsetParent", "get").mockImplementation(() =>
      visible ? document.body : null,
    );
    vi.spyOn(HTMLElement.prototype, "offsetTop", "get").mockImplementation(function (this: HTMLElement) {
      return Number(this.dataset.line) * 10;
    });
    const index = new PreviewScrollIndex(root);
    try {
      expect(index.lineAtTop(60)).toBeUndefined();
      visible = true;
      expect(index.lineAtTop(60)).toBe(5);
      expect(index.lineAtTop(110)).toBe(10);
    } finally {
      index.dispose();
    }
  });

  it("BUG-06: prepareMermaidBlocks copies data-line onto .mermaid-rendered wrapper", () => {
    const coord = new MermaidRenderCoordinator(
      async () => ({ svg: "<svg/>" }),
      () => {},
    );
    coord.initializeTheme("light");
    const root = document.createElement("main");
    root.innerHTML = '<pre data-line="42"><code class="language-mermaid">graph TD;A-->B</code></pre>';
    prepareMermaidBlocks(root, coord);
    expect(root.querySelector<HTMLElement>(".mermaid-rendered")?.dataset.line).toBe("42");
  });

  it("BUG-08 & BUG-09: MDX error syncs retained DOM policy/theme and posts renderComplete cleanly", async () => {
    vi.resetModules();
    const messages: BridgeMessage[] = [];
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = { messageHandlers: { bridge: { postMessage: (m) => messages.push(m) } } };
    await import("../src/index");
    const send = (payload: RenderPayload) => window.PlainsongBridge.receive({ name: "render", payload });
    send({
      renderID: 1,
      version: 1,
      fileKind: "mdx",
      text: "![](https://example.com/x.png)",
      baseDir: null,
      assetRootID: "r1",
      theme: "light",
      allowRemoteImages: false,
      lineBreaks: "standard",
    });
    await vi.waitFor(() =>
      expect(messages.some((m) => m.name === "renderComplete" && m.payload.renderID === 1)).toBe(true),
    );
    expect(document.querySelector("img")!.hasAttribute("src")).toBe(false);

    send({
      renderID: 2,
      version: 2,
      fileKind: "mdx",
      text: "<Broken",
      baseDir: null,
      assetRootID: "r2",
      theme: "dark",
      allowRemoteImages: true,
      lineBreaks: "standard",
    });
    await vi.waitFor(() =>
      expect(messages.some((m) => m.name === "renderComplete" && m.payload.renderID === 2)).toBe(true),
    );
    expect(document.querySelector(".mdx-error-banner")).not.toBeNull();
    expect(document.querySelector("img")!.getAttribute("src")).toBe("https://example.com/x.png");
  });

  it("refuses to export a Markdown document that could not be rendered", async () => {
    vi.resetModules();
    const messages: BridgeMessage[] = [];
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = { messageHandlers: { bridge: { postMessage: (m) => messages.push(m) } } };
    await import("../src/index");
    const root = document.getElementById("preview-root")!;
    const render = async (renderID: number, text: string) => {
      const payload: RenderPayload = {
        renderID,
        version: renderID,
        fileKind: "md",
        text,
        baseDir: null,
        assetRootID: "r1",
        theme: "light",
        allowRemoteImages: false,
        lineBreaks: "standard",
      };
      window.PlainsongBridge.receive({ name: "render", payload });
      await vi.waitFor(() =>
        expect(messages.some((m) => m.name === "renderComplete" && m.payload.renderID === renderID)).toBe(
          true,
        ),
      );
    };
    // Nested past the depth that the parser's recursion can follow.
    await render(1, `${"> ".repeat(10000)}a`);
    expect(root.childElementCount).toBe(0);
    expect(isExportBlocked(root)).toBe("render-failed");

    await render(2, "a");
    expect(root.textContent).toContain("a");
    expect(isExportBlocked(root)).toBeNull();
  });

  it("BUG-12: measureExportPDFSpans skips transformed descendants inside .mermaid-rendered and .katex", () => {
    document.body.innerHTML =
      '<main id="preview-root">' +
      '<div class="mermaid-rendered"><svg><g style="transform: translate(10px, 20px)"></g></svg></div>' +
      '<div class="katex"><span style="transform: translateY(2px)">x</span></div>' +
      "</main>";
    const measured = JSON.parse(measureExportPDFSpans(document)) as { offenders: unknown[] };
    expect(measured.offenders).toEqual([]);
  });

  it("measures math painted past its box, but not the line for today in a Gantt chart", () => {
    document.body.innerHTML =
      '<main id="preview-root">' +
      '<div class="katex"><span class="katex-mathml"><math id="hidden"></math></span>' +
      '<span id="lap">x</span></div>' +
      '<div class="mermaid-rendered"><svg><line class="today"></line></svg></div>' +
      "</main>";
    vi.spyOn(Element.prototype, "getBoundingClientRect").mockImplementation(function (this: Element) {
      const [right, bottom] =
        { lap: [2000, 90], hidden: [3000, 300] }[this.id] ?? (this.matches(".today") ? [90_000, 400] : [800, 30]);
      return new DOMRect(0, 10, right, bottom! - 10);
    });
    const { wide, paintedBottom } = JSON.parse(measureExportPDFSpans(document)) as Record<string, unknown>;
    expect(wide).toEqual([10, 90, 2000]);
    expect(paintedBottom).toBe(90);
  });

  it("BUG-19 & BUG-20: collectPreviewStyleText skips plainsong-export-layout and skipAtRule recovers after unmatched ')'", () => {
    document.head.innerHTML =
      '<style id="plainsong-export-layout">body{overflow:visible}</style><style>.user{color:red}</style>';
    const collected = collectPreviewStyleText(document, ".base{color:blue}");
    expect(collected).toContain(".base{color:blue}");
    expect(collected).toContain(".user{color:red}");
    expect(collected).not.toContain("overflow:visible");

    const sanitized = sanitizeStyleText("@import ) ; .real { color: red; }");
    expect(sanitized).toContain(".real { color: red; }");
  });

  it("BUG-07: smooth scrollToLine suppresses intermediate scroll feedback past 100ms until arrival", async () => {
    vi.resetModules();
    const messages: BridgeMessage[] = [];
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = { messageHandlers: { bridge: { postMessage: (m) => messages.push(m) } } };
    let now = 1000;
    vi.spyOn(performance, "now").mockImplementation(() => now);
    vi.spyOn(HTMLElement.prototype, "offsetParent", "get").mockReturnValue(document.body);
    vi.spyOn(HTMLElement.prototype, "offsetTop", "get").mockImplementation(function (this: HTMLElement) {
      return Number(this.dataset.line ?? 0) * 100;
    });
    let rafCb: FrameRequestCallback | undefined;
    vi.spyOn(window, "scrollTo").mockImplementation(() => {});
    vi.spyOn(window, "requestAnimationFrame").mockImplementation((cb) => {
      rafCb = cb;
      return 1;
    });
    const fireScroll = () => {
      rafCb = undefined;
      scrollHandler!();
      (rafCb as FrameRequestCallback | undefined)?.(now);
    };
    let scrollHandler: (() => void) | undefined;
    const origAdd = window.addEventListener.bind(window);
    vi.spyOn(window, "addEventListener").mockImplementation(
      (
        type: string,
        listener: EventListenerOrEventListenerObject,
        opts?: boolean | AddEventListenerOptions,
      ) => {
        if (type === "scroll" && typeof listener === "function") scrollHandler = listener as () => void;
        else origAdd(type, listener, opts);
      },
    );
    await import("../src/index");
    window.PlainsongBridge.receive({
      name: "render",
      payload: {
        renderID: 1,
        version: 1,
        fileKind: "md",
        text: "# A\n\nB\n\nC",
        baseDir: null,
        assetRootID: "r1",
        theme: "light",
        allowRemoteImages: false,
        lineBreaks: "standard",
      },
    });
    await vi.waitFor(() => expect(messages.some((m) => m.name === "renderComplete")).toBe(true));
    window.PlainsongBridge.receive({ name: "scrollToLine", payload: { line: 5, animated: true } });
    now = 1200; // past old 100ms timer, still mid-smooth-scroll (scrollY === 0 vs target 488)
    fireScroll();
    expect(messages.filter((m) => m.name === "previewScrolled")).toHaveLength(0);
    now = 1700; // after deadline expires, scroll reports normally
    fireScroll();
    expect(messages.filter((m) => m.name === "previewScrolled")).toHaveLength(1);
  });

  it("BUG-16: mid-render setTheme waits for fresh dark Mermaid before posting renderComplete", async () => {
    vi.resetModules();
    const messages: BridgeMessage[] = [];
    document.body.innerHTML = '<main id="preview-root"></main>';
    window.webkit = { messageHandlers: { bridge: { postMessage: (m) => messages.push(m) } } };
    const pending: Array<(res: { svg: string }) => void> = [];
    let currentTheme = "";
    window.PlainsongMermaid = {
      default: {
        initialize: (cfg) => {
          currentTheme = cfg.theme;
        },
        render: vi.fn(
          (id: string) =>
            new Promise<{ svg: string }>((resolve) => {
              const theme = currentTheme;
              pending.push(() => resolve({ svg: `<svg id="${id}" data-theme="${theme}"></svg>` }));
            }),
        ),
      },
    };
    await import("../src/index");
    window.PlainsongBridge.receive({
      name: "render",
      payload: {
        renderID: 1,
        version: 1,
        fileKind: "md",
        text: "```mermaid\ngraph TD\nA-->B\n```",
        baseDir: null,
        assetRootID: "r1",
        theme: "light",
        allowRemoteImages: false,
        lineBreaks: "standard",
      },
    });
    await vi.waitFor(() => expect(pending).toHaveLength(1));
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "dark", allowRemoteImages: false },
    });
    await vi.waitFor(() => expect(pending).toHaveLength(2));
    pending[0]!({ svg: "" }); // finish stale light render
    await Promise.resolve();
    await Promise.resolve();
    expect(messages.some((m) => m.name === "renderComplete")).toBe(false);
    pending[1]!({ svg: "" }); // finish fresh dark render
    await vi.waitFor(() => expect(messages.some((m) => m.name === "renderComplete")).toBe(true));
    expect(document.querySelector(".mermaid-rendered svg")?.getAttribute("data-theme")).toBe("dark");
  });
});
