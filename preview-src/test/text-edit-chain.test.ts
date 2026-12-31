import { describe, expect, it } from "vitest";
import type { RenderPayload, TextEditedPayload } from "../src/bridge";
import { SourceChain } from "../src/text-edit-chain";
import type { SourceRegion } from "../src/text-edit-source";

// docs/preview-text-editing-design.md §2.5, §2.10: the scope a join or a removal is planned
// in has the blocks beside the edited one. It is found in the block's segment unless a
// neighbour is in another segment.

const document = "# One\n\nTwo\n\nThree\n\n# Four\n\nFive\n";
// Two segments, as the segmented renderer could cut them: up to `Three`, and from `# Four`.
const cut = document.indexOf("# Four");
const segments: SourceRegion[] = [
  { source: document.slice(0, cut), offset: 0, line: 1 },
  { source: document.slice(cut), offset: cut, line: 7 },
];

function lineCount(source: string): number {
  return source.split("\n").length - (source.endsWith("\n") ? 1 : 0);
}

/** The segments the host has, of the last render's text only. */
function chain(text = document, parts = segments): { chain: SourceChain; asked: Array<{ line: number; found: boolean }> } {
  const asked: Array<{ line: number; found: boolean }> = [];
  const chain = new SourceChain({
    region: (source, line) => {
      const found = source === text ? parts.find((segment) => segment.line <= line && line < segment.line + lineCount(segment.source)) : undefined;
      asked.push({ line, found: !!found });
      return found;
    },
    post: (_payload: TextEditedPayload) => {},
  });
  const payload: RenderPayload = {
    renderID: 1, version: 1, text, fileKind: "md", baseDir: null, assetRootID: "root",
    theme: "light", allowRemoteImages: false, lineBreaks: "standard", textEditing: true,
  };
  chain.patched(payload, false);
  return { chain, asked };
}

describe("source chain scopes", () => {
  it("finds a block's neighbours in its segment when they are there", () => {
    const scope = chain().chain.scope({ tag: "p", line: 3, ordinal: 0 }, 1)!;
    expect(scope.offset).toBe(0);
    expect(scope.source).toBe("# One\n\nTwo\n\nThree");
  });

  it("joins the segment beside it when a neighbour is there", () => {
    // `Three` is the last block of the first segment; `# Four` starts the second.
    const last = chain();
    expect(last.chain.scope({ tag: "p", line: 5, ordinal: 0 }, 1)!.source).toBe("\nTwo\n\nThree\n\n# Four");
    expect(last.asked).toEqual([{ line: 5, found: true }, { line: 7, found: true }]);
    // `# Four` is the first block of the second segment; `Three` is in the first.
    const first = chain();
    expect(first.chain.scope({ tag: "h1", line: 7, ordinal: 0 }, 1)!.source).toBe("\nThree\n\n# Four\n\nFive");
    expect(first.asked).toEqual([{ line: 7, found: true }, { line: 6, found: true }]);
    // The last block of the document has no neighbour after it to look for: its segment
    // has all there is.
    const end = chain().chain.scope({ tag: "p", line: 9, ordinal: 0 }, 1)!;
    expect(end.offset).toBe(cut);
    expect(end.source).toBe("# Four\n\nFive");
  });

  it("finds a block alone in its segment, as typing plans it", () => {
    const scope = chain().chain.scope({ tag: "h1", line: 7, ordinal: 0 })!;
    expect(scope.source).toBe("# Four");
    expect(scope.offset).toBe(cut);
  });

  it("finds the segment through the edits sent since the render", () => {
    const { chain: source, asked } = chain();
    // Typing in `Two`, and a split of it that adds two lines before `Three`.
    source.send({ offset: document.indexOf("Two") + 3, length: 0, replacement: "x" });
    source.send({ offset: document.indexOf("Two") + 2, length: 0, replacement: "\n\nmid" });
    const scope = source.scope({ tag: "p", line: 3, ordinal: 0 }, 1)!;
    expect(scope.source).toBe("# One\n\nTw\n\nmidox");
    expect(asked.at(-1)).toEqual({ line: 3, found: true });
    // `Three` is on line 7 now, and was on line 5 of the render.
    const moved = source.scope({ tag: "p", line: 7, ordinal: 0 })!;
    expect(moved.source).toBe("\nThree");
    expect(asked.at(-1)).toEqual({ line: 5, found: true });
    // A line the edits wrote is in the segment they were made in.
    expect(source.scope({ tag: "p", line: 5, ordinal: 0 }, 1)!.source).toBe("\nTw\n\nmidox\n\nThree");
    expect(asked.at(-1)).toEqual({ line: 3, found: true });
  });

  it("finds the scope in the whole document when an edit spans a segment's bound", () => {
    const { chain: source } = chain();
    // `Three` joined to `# Four`'s text would be refused; any edit across the cut will do.
    source.send({ offset: document.indexOf("Three") + 5, length: 2, replacement: "\n" });
    const scope = source.scope({ tag: "p", line: 3, ordinal: 0 }, 1)!;
    expect(scope.source).toBe("# One\n\nTwo\n\nThree");
  });

  // The second segment starts with a paragraph here, which text can be typed at the start of.
  const paragraphs = "# One\n\nTwo\n\nThree\n\nFour\n\nFive";
  const at = paragraphs.indexOf("Four");
  const cutAtFour: SourceRegion[] = [
    { source: paragraphs.slice(0, at), offset: 0, line: 1 },
    { source: paragraphs.slice(at), offset: at, line: 7 },
  ];

  it("counts text typed at a segment's start in that segment only", () => {
    const { chain: source } = chain(paragraphs, cutAtFour);
    source.send({ offset: at, length: 0, replacement: "x" });
    expect(source.scope({ tag: "p", line: 5, ordinal: 0 }, 1)!.source).toBe("\nTwo\n\nThree\n\nxFour");
    expect(source.scope({ tag: "p", line: 7, ordinal: 0 })!.source).toBe("xFour");
  });

  it("finds the scope in the whole document after a join across a segment's bound", () => {
    const { chain: source } = chain(paragraphs, cutAtFour);
    // `Four` joined to `Three`: the blank line at the cut goes.
    source.send({ offset: at - 2, length: 2, replacement: "" });
    const scope = source.scope({ tag: "p", line: 5, ordinal: 0 }, 1)!;
    expect(scope.source).toBe("\nTwo\n\nThreeFour\n\nFive");
    expect(scope.offset).toBe(paragraphs.indexOf("\nTwo"));
    // `Five`, on line 7 now, has the joined block before it, which starts in the first segment.
    expect(source.scope({ tag: "p", line: 7, ordinal: 0 }, 1)!.source).toBe("\nThreeFour\n\nFive");
  });

  it("counts text written at the end of the document in the last segment", () => {
    const { chain: source } = chain(paragraphs, cutAtFour);
    source.send({ offset: paragraphs.length, length: 0, replacement: "!" });
    expect(source.scope({ tag: "p", line: 9, ordinal: 0 })!.source).toBe("\nFive!");
  });
});
