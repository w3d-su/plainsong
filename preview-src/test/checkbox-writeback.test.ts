import { beforeEach, describe, expect, it, vi } from "vitest";
import type { BridgeMessage, RenderPayload } from "../src/bridge";

const diagram = vi.hoisted(() => ({
  render: vi.fn(async () => ({ svg: "<svg></svg>" })),
  initialize: vi.fn(),
}));

let messages: BridgeMessage[];

beforeEach(async () => {
  vi.resetModules();
  diagram.render.mockReset();
  diagram.render.mockResolvedValue({ svg: "<svg></svg>" });
  // Stands in for the lazily loaded mermaid.js (src/mermaid-loader.ts).
  window.PlainsongMermaid = { default: diagram };
  messages = [];
  document.body.innerHTML = '<main id="preview-root"></main>';
  window.webkit = {
    messageHandlers: {
      bridge: {
        postMessage: (message: BridgeMessage) => messages.push(message),
      },
    },
  };
  await import("../src/index");
});

function render(renderID: number, text: string, fileKind: "md" | "mdx" = "md") {
  const payload: RenderPayload = {
    renderID,
    version: 0,
    text,
    fileKind,
    baseDir: null,
    assetRootID: "test-root",
    theme: "light",
    allowRemoteImages: false,
    lineBreaks: "standard",
  };
  window.PlainsongBridge.receive({ name: "render", payload });
}

function clickCheckbox() {
  document.querySelector<HTMLInputElement>("input[data-task-checkbox]")!.click();
  return messages.filter((message) => message.name === "checkboxToggled").at(-1);
}

async function waitForRender(renderID: number) {
  await vi.waitFor(() =>
    expect(
      messages.some((message) => message.name === "renderComplete" && message.payload.renderID === renderID),
    ).toBe(true),
  );
}

describe("checkbox DOM provenance", () => {
  it("keeps the rendered state until the source confirms a checkbox change", async () => {
    render(1, "- [ ] task");
    await waitForRender(1);
    const task = () => document.querySelector<HTMLInputElement>("input[data-task-checkbox]")!;

    // A refused edit (e.g. a read-only file) produces no new render.
    expect(clickCheckbox()?.payload).toEqual({ renderID: 1, version: 0, line: 1, checked: true });
    expect(task().checked).toBe(false);

    // Retry, then render the accepted edit.
    messages = [];
    expect(clickCheckbox()?.payload.checked).toBe(true);
    render(2, "- [x] task");
    await waitForRender(2);
    expect(task().checked).toBe(true);
    expect(clickCheckbox()?.payload.checked).toBe(false);
    expect(task().checked).toBe(true);
  });

  for (const kind of ["md", "mdx"] as const) {
    it(`reports the parser line of nested ${kind} task markers`, async () => {
      const tasks = [
        "- - [ ] nested",
        "> - - [ ] quoted",
        "1. > - [x] child",
        "- > - [ ] nested",
        "- [ ] outer\n  1. - [x] deep",
        "1. 2. [x] single",
        "-\t- [\t] tab",
      ];
      for (const [index, task] of tasks.entries()) {
        const renderID = 30 + index;
        render(renderID, `🌿\u2028intro\r\n\r\n${task}`, kind);
        await waitForRender(renderID);
        const boxes = document.querySelectorAll<HTMLInputElement>("input[data-task-checkbox]");
        expect(boxes.length).toBe(task.includes("\n") ? 2 : 1);
        boxes[boxes.length - 1]!.click();
        expect(messages.filter((message) => message.name === "checkboxToggled").at(-1)?.payload).toEqual({
          renderID,
          version: 0,
          line: task.includes("\n") ? 4 : 3,
          checked: !task.includes("[x]"),
        });
      }
    });
  }

  it("keeps the old render ID when a same-version MDX document retains the old DOM", async () => {
    render(10, "- [ ] original");
    await waitForRender(10);
    render(11, "- [ ] replacement\n<Component", "mdx");
    await waitForRender(11);
    expect(document.querySelector(".mdx-error-banner")).not.toBeNull();
    expect(clickCheckbox()).toEqual({
      name: "checkboxToggled",
      payload: { renderID: 10, version: 0, line: 1, checked: true },
    });
    render(12, "- [ ] current");
    await waitForRender(12);
    expect(clickCheckbox()?.payload).toMatchObject({ renderID: 12, version: 0 });
  });

  it("moves checkbox provenance with the DOM while Mermaid is still pending", async () => {
    render(20, "- [ ] original");
    await waitForRender(20);
    let finish!: (result: { svg: string }) => void;
    diagram.render.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    );
    render(21, "- [ ] current\n\n```mermaid\nflowchart TD\nA --> B\n```");
    await vi.waitFor(() => expect(document.querySelector(".mermaid-pending")).not.toBeNull());
    expect(
      messages.some((message) => message.name === "renderComplete" && message.payload.renderID === 21),
    ).toBe(false);
    expect(clickCheckbox()?.payload).toMatchObject({ renderID: 21, version: 0, line: 1 });
    finish({ svg: "<svg></svg>" });
    await waitForRender(21);
  });
});
