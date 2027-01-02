import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import perf100 from "../../Fixtures/perf-100kb.md?raw";
import type { BridgeMessage, RenderPayload } from "../src/bridge";
import { patchMarkdownSegments } from "../src/dom-patch";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import { markdownRangeHTML } from "../src/segment-assembly";
import { SegmentedRenderer } from "../src/segmented-render";
import { finest } from "./segmented-render-helpers";

// The bridge renders through the segmented renderer (segmented-render.ts). After edits that
// reuse segments and shift lines, the preview must show what one render of the final text
// shows, and checkbox writeback must report the task's new source line.
let messages: BridgeMessage[];

async function loadPreview(): Promise<void> {
  vi.resetModules();
  messages = [];
  document.body.innerHTML = '<main id="preview-root"></main>';
  window.webkit = { messageHandlers: { bridge: { postMessage: (message) => messages.push(message) } } };
  await import("../src/index");
}

function enqueue(
  renderID: number,
  text: string,
  fileKind: RenderPayload["fileKind"] = "md",
  images: Partial<Pick<RenderPayload, "baseDir" | "assetRootID" | "allowRemoteImages" | "lineBreaks">> = {},
): void {
  const payload: RenderPayload = {
    renderID,
    version: renderID,
    text,
    fileKind,
    assetRootID: "root",
    baseDir: null,
    theme: "light",
    allowRemoteImages: false,
    lineBreaks: "standard",
    ...images,
  };
  window.PlainsongBridge.receive({ name: "render", payload });
}

async function render(...args: Parameters<typeof enqueue>): Promise<void> {
  enqueue(...args);
  await vi.waitFor(() =>
    expect(
      messages.some((message) => message.name === "renderComplete" && message.payload.renderID === args[0]),
    ).toBe(true),
  );
}

function previewHTML(): string {
  return document.getElementById("preview-root")!.innerHTML;
}

beforeEach(loadPreview);
afterEach(() => vi.unstubAllGlobals());

describe("segmented preview rendering through the bridge", () => {
  const prose =
    Array.from(
      { length: 18 },
      (_, index) =>
        `## Section ${String(index + 1).padStart(5, "0")}\n\n${"Ordinary prose. ".repeat(80)}\n\n` +
        "- [x] Reviewed\n  - Nested list.\n\n| A | B |\n|---|---|\n| 1 | 2 |\n",
    ).join("\n") + "\n\n- [ ] Last task\n\n```swift\nlet tail = 123\n```\n";

  it.each(["blank lines", "frontmatter"])("patches prose after a zero-node segment of %s", async (kind) => {
    const prefix = kind === "blank lines" ? "\n".repeat(17000) : `---\ntitle: ${"a".repeat(17000)}\n---\n\n`;
    await render(1, prefix + prose);
    const checkbox = document.querySelector<HTMLInputElement>("input")!;
    const shifted =
      (kind === "blank lines" ? "\n" + prefix : prefix.replace("title:", "draft: true\ntitle:")) + prose;
    const edited = shifted.replace("## Section 00008", "## Edited section");
    const parse = vi.spyOn(Element.prototype, "innerHTML", "set");
    try {
      await render(2, shifted);
      expect(parse).not.toHaveBeenCalled();
      await render(3, edited);
      const parsed = parse.mock.calls.map(([html]) => html).join("");
      expect(parsed).toContain("Edited section");
      expect(parsed).not.toContain("Last task");
    } finally {
      parse.mockRestore();
    }
    expect(document.querySelector("input")).toBe(checkbox);
    checkbox.click();
    expect(messages.at(-1)?.payload).toMatchObject({
      line: edited.split("\n").indexOf("- [x] Reviewed") + 1,
    });
    const incremental = previewHTML();
    await loadPreview();
    await render(1, edited);
    expect(previewHTML()).toBe(incremental);
  });

  it("keeps source lines exact when two invisible segments change by different line counts", async () => {
    const renderer = new SegmentedRenderer("md", finest);
    const parse = (html: string) => {
      const root = document.createElement("main");
      root.innerHTML = html;
      return root;
    };
    const source = "# First\n\n<!-- one -->\n\n# Middle\n\n<!-- two -->\n\n# Last";
    const initial = await renderer.renderPreview(source);
    const root = parse(initial.html);
    const edited = source.replace("one", "one\nline").replace("two", "two\nmore\nlines");
    const next = await renderer.renderPreview(edited);
    expect(patchMarkdownSegments(root, initial.segments!, next.segments!, parse).patched).toBe(true);
    expect(root.innerHTML).toBe(parse(await renderMarkdown(edited)).innerHTML);
  });

  it("keeps the tail's highlighted nodes and reconciles checkbox state across insertions and deletions", async () => {
    await render(1, prose);
    const tail = document.querySelector("pre:last-child code span")!;
    const checkbox = Array.from(document.querySelectorAll<HTMLInputElement>("input")).at(-1)!;
    const original = previewHTML();
    const checked = document.querySelector<HTMLInputElement>("input[checked]")!;
    checked.checked = false;
    checkbox.click();
    const edited = prose.replace("## Section 00008", "Added paragraph.\n\n## Section 00008");
    const parse = vi.spyOn(Element.prototype, "innerHTML", "set");
    try {
      await render(2, edited);
      const parsed = parse.mock.calls.map(([html]) => html).join("");
      expect(parsed).toContain("Added paragraph.");
      expect(parsed).not.toContain("Last task");
    } finally {
      parse.mockRestore();
    }
    expect(tail).toBeTruthy();
    expect(document.querySelector("pre:last-child code span")).toBe(tail);
    expect(checkbox.isConnected).toBe(true);
    expect(checkbox.checked).toBe(false);
    expect(checked.checked).toBe(true);
    checkbox.click();
    expect(messages.at(-1)?.payload).toMatchObject({
      renderID: 2,
      version: 2,
      line: edited.split("\n").indexOf("- [ ] Last task") + 1,
      checked: true,
    });
    const incremental = previewHTML();
    await render(3, prose);
    expect(previewHTML()).toBe(original);
    expect(checkbox.checked).toBe(false);
    await loadPreview();
    await render(1, edited);
    expect(incremental).toBe(previewHTML());
  });

  it(
    "matches fresh HTML when edits move segment separators and duplicate heading IDs",
    { timeout: 60_000 },
    async () => {
      const middle = prose.indexOf("## Section 00008");
      const edits = [
        prose,
        prose.slice(middle),
        prose,
        prose.slice(0, middle),
        prose,
        `## Section 00008\n\n${prose}`,
      ];
      const expected = new Map<string, string>();
      for (const text of new Set(edits)) {
        await loadPreview();
        await render(1, text);
        expected.set(text, previewHTML());
      }
      await loadPreview();
      for (const [index, text] of edits.entries()) {
        await render(index + 1, text);
        expect(previewHTML()).toBe(expected.get(text));
      }
    },
  );

  it("compares a queued edit with the last displayed document", async () => {
    const latest = prose.replace("## Section 00008", "A new paragraph.\n\n## Section 00008");
    await render(1, prose);
    enqueue(2, latest.replace("Last task", "Discarded task"));
    await render(3, latest);
    expect(
      messages.some((message) => message.name === "renderComplete" && message.payload.renderID === 2),
    ).toBe(false);
    const incremental = previewHTML();
    await loadPreview();
    await render(1, latest);
    expect(incremental).toBe(previewHTML());
  });

  it("updates retained images after a workspace or remote policy change", async () => {
    const text = prose + "\n![local](./tail.png) ![remote](https://example.com/tail.png)";
    const image = (alt: string) => document.querySelector<HTMLImageElement>(`img[alt="${alt}"]`)!;
    await render(1, text, "md", { baseDir: "first", assetRootID: "one" });
    expect(image("remote").hasAttribute("src")).toBe(false);
    const edited = text.replace("## Section 00001", "# Edited");
    await render(2, edited, "md", { baseDir: "second", assetRootID: "one" });
    expect(image("local").src).toContain("second/tail.png?plainsong-root=one");
    await render(3, text, "md", { baseDir: "second", assetRootID: "two" });
    expect(image("local").src).toContain("second/tail.png?plainsong-root=two");
    await render(4, edited, "md", { baseDir: "second", assetRootID: "two", allowRemoteImages: true });
    expect(image("remote").src).toBe("https://example.com/tail.png");
    window.PlainsongBridge.receive({
      name: "setTheme",
      payload: { theme: "dark", allowRemoteImages: false },
    });
    await vi.waitFor(() => expect(image("remote").hasAttribute("src")).toBe(false));
    await render(5, text, "md", { baseDir: "second", assetRootID: "two" });
    expect(image("remote").hasAttribute("src")).toBe(false);
  });

  it("restores the preview after export finalizes or a root child goes missing", async () => {
    vi.stubGlobal("__PLAINSONG_BASE_CSS__", "");
    vi.stubGlobal("__PLAINSONG_KATEX_CSS__", "");
    await render(1, prose);
    const root = document.getElementById("preview-root")!;
    for (const phase of ["discovery", "finalization"] as const) {
      window.PlainsongBridge.receive({
        name: "exportHTML",
        payload: {
          exportID: 1,
          renderID: 1,
          phase,
          resourceOutcomes: [],
          documentTitle: null,
        },
      });
      await vi.waitFor(() =>
        expect(messages.at(-1)?.payload).toMatchObject({
          state: { kind: phase === "discovery" ? "resourcesNeeded" : "ready" },
        }),
      );
    }
    const edited = prose.replace("## Section 00008", "# Edited");
    await render(2, edited);
    const restored = root.innerHTML;
    root.lastChild!.remove();
    await render(3, prose);
    await loadPreview();
    await render(1, prose);
    expect(root.innerHTML).toBe(previewHTML());
    await render(2, edited);
    expect(restored).toBe(previewHTML());
  });

  it("moves the source lines of math in table cells and bold text", async () => {
    const source = `${prose}\n\n| $a$ | B |\n|---|---|\n| $b$ | 2 |\n\nText **bold _x $c$_**.\n\n> $$\n> d\n> $$\n`;
    await render(1, source);
    let edited = source;
    for (let renderID = 2; renderID < 5; renderID += 1) {
      edited = `New line.\n\n${edited}`;
      await render(renderID, edited);
    }
    const incremental = previewHTML();
    await loadPreview();
    await render(1, edited);
    expect(incremental).toBe(previewHTML());
  });

  it.each(["", "$x$\n\n"])(
    "reports the current line of a checkbox in an MDX table cell after %j",
    async (math) => {
      const cell = "<table><tbody><tr><td>\n\n- [ ] cell\n\n</td></tr></tbody></table>\n";
      const source = `${prose}\n\n${math}${cell}`;
      await render(1, source, "mdx");
      const edited = `One.\n\nTwo.\n\n${source}`;
      await render(2, edited, "mdx");
      document.querySelector<HTMLInputElement>("td input")!.click();
      expect(messages.at(-1)?.payload).toMatchObject({ line: edited.split("\n").indexOf("- [ ] cell") + 1 });
    },
  );

  it("keeps every block of an MDX document whose authored HTML parses into other nodes", async () => {
    // The parser makes three nodes of the paragraph around the `<div>`. Each dropped `<iframe>` leaves
    // two newlines, which it reads as one node. The total is the same as in the tree.
    const paragraphs = Array.from({ length: 30 }, (_, i) => `Paragraph ${i + 1}. ${"Words. ".repeat(90)}`);
    const source = [
      "<div>One line</div>",
      ...paragraphs.slice(0, 20),
      '<iframe src="https://example.com/a" />',
      ...paragraphs.slice(20, 25),
      '<iframe src="https://example.com/b" />',
      ...paragraphs.slice(25),
      "- [ ] Last task\n",
    ].join("\n\n");
    const edited = source.replace("Paragraph 14.", "Inserted.\n\nParagraph 14, edited.");
    await render(1, source, "mdx");
    const last = document.getElementById("preview-root")!.lastElementChild;
    await render(2, edited, "mdx");
    const expected = document.createElement("main");
    expected.innerHTML = await renderMdx(edited);
    expect(previewHTML()).toBe(expected.innerHTML);
    expect(document.getElementById("preview-root")!.lastElementChild).toBe(last);
    document.querySelector<HTMLInputElement>("input")!.click();
    expect(messages.at(-1)?.payload).toMatchObject({ line: edited.split("\n").indexOf("- [ ] Last task") + 1 });
  });

  it("switches between ordinary segments and a nested diagram with a global ordinal", async () => {
    const diagram = "> ```mermaid\n> flowchart TD\n> A --> B\n> ```";
    window.PlainsongMermaid = {
      default: { initialize: vi.fn(), render: async () => ({ svg: "<svg></svg>" }) },
    };
    try {
      await render(1, prose);
      const original = previewHTML();
      await render(2, prose.replace("## Section 00008", diagram) + "\n" + diagram);
      expect(
        Array.from(
          document.querySelectorAll<HTMLElement>(".mermaid-rendered svg"),
          (svg) => svg.parentElement?.dataset.mermaidOrdinal,
        ),
      ).toEqual(["0", "1"]);
      await render(3, prose);
      expect(previewHTML()).toBe(original);
    } finally {
      delete window.PlainsongMermaid;
    }
  });

  it("keeps unchanged math in place and matches the full HTML after each edit", async () => {
    for (const [kind, whole] of [
      ["md", renderMarkdown],
      ["mdx", renderMdx],
    ] as const) {
      await loadPreview();
      const source = "$a$ and $a$\n\n$$\na\n$$";
      const edits = [
        source,
        source.replace("and $a$", "and $b$"),
        source.replace("and $a$", "and $\\badcmd$"),
        "$\\badcmd$ and $\\badcmd$",
        source,
        "prefix\n\n" + source,
        source + "\n\n[ref]: /target",
        source + '\n\n`<span data-plainsong-math-slot="0"></span>`',
      ];
      let firstMath: Element | null = null;
      for (const [index, text] of edits.entries()) {
        await render(index + 1, text, kind);
        const expected = document.createElement("main");
        expected.innerHTML = await whole(text);
        expect(previewHTML()).toBe(expected.innerHTML);
        const first = document.querySelector(".katex");
        if (index === 0) firstMath = first;
        if (index === 1 || index === 2) expect(first).toBe(firstMath);
      }
    }
  });

  it("renders authored MDX math with its enclosing element and cannot claim a math slot", async () => {
    const text =
      '<div className="math-inline">$x$ tail</div>\n\n<span data-plainsong-math-slot="0">authored</span>\n\n$x$';
    await render(1, text, "mdx");
    const expected = document.createElement("main");
    expected.innerHTML = await renderMdx(text);
    expect(previewHTML()).toBe(expected.innerHTML);
    expect(previewHTML()).toContain("authored");
    expect(previewHTML()).not.toContain("data-plainsong-math-slot");
  });

  it("shows the same preview as one render of the final text", { timeout: 60_000 }, async () => {
    const middle = perf100.indexOf("\n## Section 00008");
    // Shift every later line, and repeat a heading so later IDs gain suffixes.
    const inserted = `${perf100.slice(0, middle)}\n## Section 00001\n\nInserted $x$ and\ntwo lines.\n${perf100.slice(middle)}`;
    const end = inserted.lastIndexOf("\n## Section");
    const edits = [
      perf100,
      inserted,
      `${inserted.slice(0, end)}\n\nTyped near the end.\n${inserted.slice(end)}`,
    ];
    for (const [index, text] of edits.entries()) await render(index + 1, text);
    const incremental = previewHTML();

    await loadPreview();
    await render(1, edits.at(-1)!);
    expect(incremental).toBe(previewHTML());
  });

  it("renders each file kind with its own pipeline after a switch", { timeout: 60_000 }, async () => {
    const mdx = `import Button from "./Button"\n\n${perf100.replace(/^---[\s\S]*?\n---\n/u, "")}\n\n<Button>Go</Button>\n`;
    await render(1, perf100);
    await render(2, mdx, "mdx");
    const edited = `${perf100}\n\nTyped at the end.\n`;
    await render(3, edited);
    const switched = previewHTML();

    await loadPreview();
    await render(1, edited);
    expect(switched).toBe(previewHTML());
  });

  it("re-renders every segment when the line-break setting changes", { timeout: 60_000 }, async () => {
    const preserved = (renderID: number) => render(renderID, perf100, "md", { lineBreaks: "preserve" });
    await render(1, perf100);
    const standard = previewHTML();
    expect(standard).not.toMatch(/<br>\n[^<]/u);

    await preserved(2);
    const switched = previewHTML();
    expect(switched).toMatch(/<br>\n[^<]/u);
    await loadPreview();
    await preserved(1);
    expect(switched).toBe(previewHTML());

    await render(2, perf100);
    expect(previewHTML()).toBe(standard);
  });

  it("reports a task's current source line after an edit above it", { timeout: 60_000 }, async () => {
    await render(1, perf100);
    const edited = `Inserted paragraph.\n\nSecond line.\n\n${perf100}`;
    await render(2, edited);

    document.querySelectorAll<HTMLInputElement>('input[data-task-checkbox="true"]')[10]!.click();
    const toggle = messages.filter((message) => message.name === "checkboxToggled").at(-1);
    const taskLines = edited
      .split("\n")
      .flatMap((source, index) => (/^- \[[ x]\] /u.test(source) ? [index + 1] : []));
    expect(toggle?.name === "checkboxToggled" ? toggle.payload.line : undefined).toBe(taskLines[10]);
  });

  it("numbers the diagrams by their code blocks, not by the word in other code", async () => {
    const fence = (language: string) => "```" + language + "\ngraph TD; A-->B\n```\n";
    const text = {
      md: [
        "Inline `language-mermaid` and `lang-mermaid`.\n",
        fence("mermaidjs"),
        fence("mermaid"),
        "~~~mermaid\ngraph LR; B-->C\n~~~\n",
        "- item\n\n  " + fence("mermaid").replaceAll("\n", "\n  ").trimEnd() + "\n",
        fence("mermaid"),
      ].join("\n"),
      mdx: [
        '<pre><code className="language-mermaid">{"graph TD; A"}</code></pre>\n',
        'Inline <code className="language-mermaid">x</code>.\n',
        fence("mermaid"),
        fence("mermaid"),
      ].join("\n"),
    };
    for (const kind of ["md", "mdx"] as const) {
      const { segments } = await new SegmentedRenderer(kind, finest).renderPreview(text[kind]);
      expect(segments!.length, kind).toBeGreaterThan(2);
      for (const [index, segment] of segments!.entries()) {
        const before = document.createElement("div");
        before.innerHTML = markdownRangeHTML(segments!, 0, index);
        expect(segment.mermaidOffset, `${kind} ${index}`).toBe(
          before.querySelectorAll("pre > code.language-mermaid").length,
        );
      }
      expect(segments!.at(-1)!.mermaidOffset, kind).toBeGreaterThan(1);
    }
  });
});
