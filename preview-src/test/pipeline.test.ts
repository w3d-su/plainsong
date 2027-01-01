import { describe, expect, it } from "vitest";
import kitchenSink from "../../Fixtures/kitchen-sink.md?raw";
import kitchenSinkMdx from "../../Fixtures/kitchen-sink.mdx?raw";
import mdxSyntaxError from "../../Fixtures/mdx-syntax-error.mdx?raw";
import { mdxErrorDetails } from "../src/mdx";
import { rewriteImageSources } from "../src/images";
import { renderMarkdown, renderMdx } from "../src/pipeline";

describe("markdown preview pipeline", () => {
  it("renders the kitchen sink fixture", async () => {
    await expect(renderMarkdown(kitchenSink)).resolves.toMatchSnapshot();
  });

  it.each([
    ["<https://example.com/x)y?q=1>", "https://example.com/x)y?q=1"],
    ["<https://example.com/a\\<b\\>c>", "https://example.com/a%3Cb%3Ec"],
    ["<https://example.com/a\\\\>", "https://example.com/a%5C"],
    ["https://example.com/?a=1\\&amp;b=2", "https://example.com/?a=1&amp;b=2"],
    ["<https://example.com/(x)?q=\\&copy;>", "https://example.com/(x)?q=&copy;"],
  ])("keeps the whole smart-paste destination %s in a single link", async (destination, expected) => {
    const container = document.createElement("div");
    container.innerHTML = await renderMarkdown("[讀🧪](" + destination + ") more");
    expect(container.querySelectorAll("a")).toHaveLength(1);
    expect(container.querySelector("a")?.getAttribute("href")).toBe(expected);
    expect(container.textContent?.trim()).toBe("讀🧪 more");
  });

  it.each([
    ["assets/a%0Ab.png", "assets/a\nb.png"],
    ["assets/a%250Ab.png", "assets/a%0Ab.png"],
    ["assets/a%5Cb.png", "assets/a\\b.png"],
    ["<assets/a%5Cb).png>", "assets/a\\b).png"],
    ["<assets/50%25 off.png>", "assets/50% off.png"],
    ["assets/a%26amp;b.png", "assets/a&amp;b.png"],
    ["assets/a%26#10;b.png", "assets/a&#10;b.png"],
  ])("points the inserted image %s at its own file in MD and MDX", async (destination, path) => {
    for (const render of [renderMarkdown, renderMdx]) {
      const container = document.createElement("div");
      container.innerHTML = await render(`![](${destination})`);
      rewriteImageSources(container, null, false, "root-1");
      const source = container.querySelector("img")?.getAttribute("src") ?? "";
      expect(source.startsWith("asset://assets/")).toBe(true);
      expect(decodeURIComponent(source.slice("asset://".length, source.indexOf("?")))).toBe(path);
    }
  });

  it("adds data-line attributes to block elements", async () => {
    const html = await renderMarkdown("# Title\n\nParagraph\n\n- [ ] Task\n");

    expect(html).toContain('<h1 id="plainsong-heading-title" data-line="1">Title</h1>');
    expect(html).toContain('<p data-line="3">Paragraph</p>');
    expect(html).toContain('data-line="5"');
  });

  it("keeps a workspace SVG as an image and rewrites it to a scoped asset URL", async () => {
    const container = document.createElement("div");
    container.innerHTML = await renderMarkdown("![Logo](../images/logo.svg)\n\n![Upper](Diagram.SVG)\n");
    rewriteImageSources(container, "content/posts", false, "root-1");
    const sources = Array.from(container.querySelectorAll("img"), (image) => image.getAttribute("src"));
    expect(sources).toEqual([
      "asset://content/images/logo.svg?plainsong-root=root-1",
      "asset://content/posts/Diagram.SVG?plainsong-root=root-1",
    ]);
    expect(container.querySelector("svg")).toBeNull();
  });

  it("drops raw inline SVG markup", async () => {
    const html = await renderMarkdown(
      '<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"><circle r="4"/></svg>\n\nAfter\n',
    );
    expect(html.toLowerCase()).not.toContain("<svg");
    expect(html).not.toContain("onload");
    expect(html).toContain("After");
  });
});

describe.each([
  ["Markdown", renderMarkdown],
  ["MDX", renderMdx],
] as const)("%s network hint policy", (_name, render) => {
  it.each([
    ["preconnect", '<link rel="preconnect" href="https://example.invalid/preconnect" />'],
    ["dns-prefetch", '<link rel="dns-prefetch" href="//example.invalid/dns" />'],
    ["prefetch", '<link rel="prefetch" href="https://example.invalid/prefetch" />'],
    ["refresh", '<meta http-equiv="refresh" content="0;url=https://example.invalid/refresh" />'],
  ])("drops %s from user content", async (_hint, markup) => {
    const html = await render(`Before hint\n\n${markup}\n\nAfter hint\n`);
    const container = document.createElement("div");
    container.innerHTML = html;

    expect(container.querySelector("link, meta")).toBeNull();
    expect(html).not.toContain("example.invalid");
    expect(html).toContain("Before hint");
    expect(html).toContain("After hint");
  });
});

describe("mdx preview pipeline", () => {
  it("does not turn an authored task-list class into a document task toggle", async () => {
    const html = await renderMdx(
      [
        '<ul class="contains-task-list">',
        '  <li class="task-list-item note"><input type="checkbox" /> fake</li>',
        '  <li class={"task-list-item"}><input type="checkbox" /> fake</li>',
        "</ul>",
        "",
        "- [ ] real",
        "",
      ].join("\n"),
    );
    const root = document.createElement("div");
    root.innerHTML = html;

    expect(root.querySelector("ul")!.className).toBe("");
    expect(root.querySelector("li")!.className).toBe("");
    expect(root.querySelectorAll("[data-task-checkbox]")).toHaveLength(1);
    expect(root.querySelector("li.task-list-item [data-task-checkbox]")).not.toBeNull();
  });

  it("drops authored preview-internal attributes and classes but keeps data images", async () => {
    const html = await renderMdx(
      [
        "first",
        "",
        '<div data-line="1" class="note mermaid-pending mermaid-rendered mdx-error-banner">',
        '  <input type="checkbox" data-task-checkbox="true" /> <span data-line="1">s</span>',
        "</div>",
        "",
        '<math altimg="https://evil.example/a.png" alttext="x"><mi>x</mi></math>',
        "",
        "![a](data:image/png;base64,iVBORw0KGgo=)",
        "",
        "- [ ] task",
        "",
      ].join("\n"),
    );
    const root = document.createElement("div");
    root.innerHTML = html;

    const div = root.querySelector("div")!;
    expect(div.className).toBe("note");
    expect(div.dataset.line).toBe("3");
    expect(div.querySelector("input")!.hasAttribute("data-task-checkbox")).toBe(false);
    expect(div.querySelector("span")!.hasAttribute("data-line")).toBe(false);
    expect(root.querySelector("math")!.getAttributeNames()).toEqual(["alttext"]);
    expect(root.querySelector("img")!.getAttribute("src")).toBe("data:image/png;base64,iVBORw0KGgo=");
    // The generated task checkbox still carries its marker.
    expect(root.querySelector("li input")!.getAttribute("data-task-checkbox")).toBe("true");
  });

  it("renders the MDX kitchen sink fixture", async () => {
    await expect(renderMdx(kitchenSinkMdx)).resolves.toMatchSnapshot();
  });

  it("renders MDX syntax as non-executed placeholders", async () => {
    const html = await renderMdx(`import Button from "./Button"

<Button tone="info" count={2}>
  **Child markdown**
</Button>

Inline <Badge tone="success">Ready</Badge> and {readingTime}.
`);

    expect(html).toContain("mdx-esm-placeholder");
    expect(html).toContain('⟨import Button from "./Button"⟩');
    expect(html).toContain("mdx-component-card mdx-component-card-flow");
    expect(html).toContain('<span class="mdx-component-name">Button</span>');
    expect(html).toContain('tone="info" count={2}');
    expect(html).toContain("<strong>Child markdown</strong>");
    expect(html).toContain("mdx-component-card mdx-component-card-text");
    expect(html).toContain('<span class="mdx-component-name">Badge</span>');
    expect(html).toContain('<code class="mdx-expression-chip">{readingTime}</code>');
  });

  it("renders lowercase JSX as sanitized HTML", async () => {
    const html = await renderMdx(`<div className="note" onclick="alert('x')">
  <strong>Safe</strong>
  <script>alert("nope")</script>
  <img src={"./asset.png"} onerror="alert('x')" alt="Asset" />
</div>
`);

    expect(html).toContain('<div class="note" data-line="1">');
    expect(html).toContain("<strong>Safe</strong>");
    expect(html).toContain('<img src="./asset.png" alt="Asset">');
    expect(html).not.toContain("<script");
    expect(html).not.toContain("onclick");
    expect(html).not.toContain("onerror");
  });

  it("rejects inline SVG lowercase HTML without leaking payloads", async () => {
    const html = await renderMdx(`<div className="safe-note">
  <svg viewBox="0 0 10 10" aria-label="svg-attr-payload" data-secret="svg-data-payload" onclick="alert('svg-click')">
    <title>svg-title-payload</title>
    <desc>svg-desc-payload</desc>
    <path d="M0 0H10V10Z" fill="url(#paint)" onload="alert('path-load')">path-text-payload</path>
  </svg>
  <p>Visible after SVG</p>
</div>
`);

    expect(html).toContain('<div class="safe-note" data-line="1">');
    expect(html).toContain("Visible after SVG");
    expect(html).not.toContain("<svg");
    expect(html).not.toContain("<path");
    expect(html).not.toContain("viewBox");
    expect(html).not.toContain("svg-attr-payload");
    expect(html).not.toContain("svg-data-payload");
    expect(html).not.toContain("svg-click");
    expect(html).not.toContain("svg-title-payload");
    expect(html).not.toContain("svg-desc-payload");
    expect(html).not.toContain("M0 0H10V10Z");
    expect(html).not.toContain("url(#paint)");
    expect(html).not.toContain("path-load");
    expect(html).not.toContain("path-text-payload");
  });

  it("strips unsafe MDX preview styles and attributes", async () => {
    const html =
      await renderMdx(`<div className="safe-note" style="position: fixed; z-index: 2147483647; width: 999999px; height: 999999px; background: url(https://example.invalid/pixel.png)" onclick="alert('x')">
  <span style="position:fixed">Visible copy</span>
  <a href="javascript:alert('link')" title="Link">Bad link</a>
  <img src="./asset.png" alt="Asset" width={"999999"} height={"999999"} onerror="alert('x')" />
  <script>alert("script-payload")</script>
  <style>{\`body { background: url(https://example.invalid/style.png); }\`}</style>
  <iframe srcDoc="<script>alert('srcdoc')</script>"></iframe>
  <object data="javascript:alert('object')"></object>
  <embed src="javascript:alert('embed')" />
</div>
`);

    expect(html).toMatchSnapshot();
    expect(html).toContain('<div class="safe-note" data-line="1">');
    expect(html).toContain("<span>Visible copy</span>");
    expect(html).toContain('<a title="Link">Bad link</a>');
    expect(html).toContain('<img src="./asset.png" alt="Asset">');
    expect(html).not.toMatch(/\sstyle=/iu);
    expect(html).not.toMatch(/\s(?:onerror|onclick)=/iu);
    expect(html).not.toMatch(/\s(?:width|height)=/iu);
    expect(html).not.toContain("position: fixed");
    expect(html).not.toContain("position:fixed");
    expect(html).not.toContain("z-index");
    expect(html).not.toContain("999999");
    expect(html).not.toContain("background:");
    expect(html).not.toContain("url(");
    expect(html).not.toContain("<script");
    expect(html).not.toContain("script-payload");
    expect(html).not.toContain("<style");
    expect(html).not.toContain("<iframe");
    expect(html).not.toContain("srcdoc");
    expect(html).not.toContain("<object");
    expect(html).not.toContain("<embed");
    expect(html).not.toContain("javascript:");
  });

  it("keeps MDX math rendering after SVG policy tightening", async () => {
    const html = await renderMdx("Inline math: $a^2 + b^2 = c^2$.\n\nVector math: $\\vec{E}$.\n");

    expect(html).toContain('class="katex"');
    expect(html).toContain("<math");
    expect(html).toContain("<mover");
    expect(html).toContain('encoding="application/x-tex"');
    expect(html).toContain("<svg");
    expect(html).toContain("<path");
  });

  it("preserves data-line attributes on MDX block elements", async () => {
    const html = await renderMdx(`# Title

<Callout>
  Body
</Callout>
`);

    expect(html).toContain('<h1 id="plainsong-heading-title" data-line="1">Title</h1>');
    expect(html).toContain('class="mdx-component-card mdx-component-card-flow" data-line="3"');
  });

  it("keeps MDX task-list checkboxes clickable for source writeback", async () => {
    const source = "- [ ] task\n- [x] done\n";
    const mdInputs = (await renderMarkdown(source)).match(/<input[^>]*>/g) ?? [];
    const mdxInputs = (await renderMdx(source)).match(/<input[^>]*>/g) ?? [];

    expect(mdxInputs).toHaveLength(2);
    expect(mdxInputs).toEqual(mdInputs);

    for (const input of mdxInputs) {
      expect(input).toContain('data-task-checkbox="true"');
      expect(input).not.toContain("disabled");
    }
  });

  it("surfaces syntax errors without blanking and recovers after a fix", async () => {
    const lastGood = await renderMdx("# Good\n\n<Callout>Still visible</Callout>\n");
    let banner = "";

    try {
      await renderMdx(mdxSyntaxError);
    } catch (error) {
      const d = mdxErrorDetails(error);
      banner = `<aside class="mdx-error-banner"><strong>MDX syntax error on line ${d.line}</strong><span>${d.message}</span></aside>`;
    }

    expect(banner).toContain("MDX syntax error on line");
    expect(`${banner}${lastGood}`).toContain("<h1");
    expect(`${banner}${lastGood}`).toContain("Good");

    const fixed = `${mdxSyntaxError}\n</Callout>\n`;
    await expect(renderMdx(fixed)).resolves.toContain("mdx-component-card");
  });

  it("does not execute scripts or MDX expressions", async () => {
    const marker = "__plainsongMdxExecuted";
    (globalThis as Record<string, unknown>)[marker] = false;

    const html = await renderMdx(`<div>
  {globalThis.${marker} = true}
  <script>globalThis.${marker} = true</script>
</div>
`);

    expect((globalThis as Record<string, unknown>)[marker]).toBe(false);
    expect(html).toContain(`{globalThis.${marker} = true}`);
    expect(html).not.toContain("<script");
  });

  it("does not typeset an MDX element whose class expression names a math class", async () => {
    const html = await renderMdx('<span className={"math-inline"}>a_b</span>\n');
    expect(html).not.toContain("katex");
    expect(html).toContain("a_b");
  });
});
