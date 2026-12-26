import { describe, expect, it } from "vitest";
import type { PreviewFileKind } from "../src/bridge";
import { renderMarkdown, renderMdx } from "../src/pipeline";
import { type BlockKey, blockForKey, blockKey, candidateBlocks, domOwnText } from "../src/text-edit-dom";
import { type BlockTextModel, modelForBlock } from "../src/text-edit-plan";
import { scopeForBlock } from "../src/text-edit-source";
import {
  type PendingBlock,
  type StructurePlan,
  planBreak,
  planDrop,
  planFill,
  planJoin,
  planRemove,
  planReturn,
} from "../src/text-edit-structure";

// docs/preview-text-editing-design.md §2.10, gate PT13. The oracle is the shipped pipeline:
// the edited document is rendered, and its blocks must show exactly what was planned.

async function preview(kind: PreviewFileKind, source: string): Promise<HTMLElement> {
  const root = document.createElement("main");
  root.innerHTML = kind === "md" ? await renderMarkdown(source) : await renderMdx(source);
  return root;
}

/** What every block with text shows, in order. */
function shown(root: Element): string[] {
  return candidateBlocks(root).filter((element) => domOwnText(element) !== "").map((element) => `${element.tagName}:${domOwnText(element)}`);
}

interface Found {
  key: BlockKey;
  model: BlockTextModel;
}

/** The first block that shows `text`. Its scope has `neighbours` blocks on each side. */
async function block(source: string, text: string, neighbours = 0, kind: PreviewFileKind = "md"): Promise<Found> {
  const root = await preview(kind, source);
  const element = candidateBlocks(root).find((candidate) => domOwnText(candidate) === text);
  expect(element, `no block shows ${JSON.stringify(text)}`).toBeDefined();
  const key = blockKey(root, element!)!;
  const scope = scopeForBlock(kind, { source, offset: 0, line: 1 }, key, undefined, neighbours);
  const model = scope && modelForBlock(scope, key, text);
  expect(model, `block ${JSON.stringify(text)} has no model`).toBeDefined();
  return { key, model: model! };
}

type Edit = Extract<StructurePlan, { offset: number }>;

function applied(source: string, plan: Edit): string {
  return source.slice(0, plan.offset) + plan.replacement + source.slice(plan.offset + plan.length);
}

/** The edited document, after checking with the pipeline that it shows `expected` and
 * that the block the plan puts the caret in is there with its text. */
async function expectShows(source: string, plan: StructurePlan, expected: string[], kind: PreviewFileKind = "md"): Promise<string> {
  if (plan.kind === "pending" || plan.kind === "rejected") throw new Error(`not an edit: ${JSON.stringify(plan)}`);
  const edited = applied(source, plan);
  const root = await preview(kind, edited);
  expect(shown(root)).toEqual(expected);
  if (plan.kind === "edit") {
    const element = blockForKey(root, plan.model.key);
    expect(element && domOwnText(element), "the caret's block").toBe(plan.model.text);
  }
  return edited;
}

/** Return in the block that shows `text`, with the caret after `before`. */
async function split(source: string, text: string, before: string, expected: string[], preferredRun?: number): Promise<string> {
  const { model } = await block(source, text);
  expect(text.startsWith(before)).toBe(true);
  const plan = planReturn(model, before.length, preferredRun);
  expect(plan).toMatchObject({ kind: "edit", caret: 0 });
  return expectShows(source, plan, expected);
}

/** Return at the end of the block that shows `text`: the pending block it leaves. */
async function pendingAfter(source: string, text: string): Promise<PendingBlock> {
  const { model } = await block(source, text);
  const plan = planReturn(model, text.length);
  if (plan.kind !== "pending") throw new Error(`not pending: ${JSON.stringify(plan)}`);
  expect(plan.side).toBe("after");
  return plan.block;
}

/** Return at the start of the block that shows `text`, planned with the blocks next to it. */
async function pendingBefore(source: string, text: string): Promise<PendingBlock> {
  const { model } = await block(source, text, 1);
  const plan = planReturn(model, 0);
  if (plan.kind !== "pending") throw new Error(`not pending: ${JSON.stringify(plan)}`);
  expect(plan.side).toBe("before");
  return plan.block;
}

describe("Return in the middle of a block", () => {
  it("splits a paragraph, and drops the blanks at the cut", async () => {
    expect(await split("Hello world\n", "Hello world", "Hello", ["P:Hello", "P:world"])).toBe("Hello\n\nworld\n");
    expect(await split("Hello world\n", "Hello world", "Hello ", ["P:Hello", "P:world"])).toBe("Hello\n\nworld\n");
    expect(await split("臺灣🎉好\n\nTail\n", "臺灣🎉好", "臺灣🎉", ["P:臺灣🎉", "P:好", "P:Tail"])).toBe("臺灣🎉\n\n好\n\nTail\n");
  });

  it("uses the document's line ending", async () => {
    expect(await split("Hello world\r\n\r\nTail\r\n", "Hello world", "Hello", ["P:Hello", "P:world", "P:Tail"]))
      .toBe("Hello\r\n\r\nworld\r\n\r\nTail\r\n");
  });

  it("repeats the line prefix of a block quote", async () => {
    expect(await split("> Hello world\n", "Hello world", "Hello", ["P:Hello", "P:world"])).toBe("> Hello\n>\n> world\n");
    expect(await split("> one\n> two\n", "one\ntwo", "one\n", ["P:one", "P:two"])).toBe("> one\n>\n> two\n");
  });

  it("ends formatting before the cut and starts it again after", async () => {
    expect(await split("a **bold text** c\n", "a bold text c", "a bold", ["P:a bold", "P:text c"])).toBe("a **bold**\n\n**text** c\n");
    expect(await split("see [the docs](https://e.com) now\n", "see the docs now", "see the", ["P:see the", "P:docs now"]))
      .toBe("see [the](https://e.com)\n\n[docs](https://e.com) now\n");
    expect(await split("a ***b c*** d\n", "a b c d", "a b", ["P:a b", "P:c d"])).toBe("a ***b***\n\n***c*** d\n");
  });

  it("cuts outside formatting the caret is at the edge of", async () => {
    expect(await split("a **b** c\n", "a b c", "a b", ["P:a b", "P:c"], 1)).toBe("a **b**\n\nc\n");
    expect(await split("a **b** c\n", "a b c", "a ", ["P:a", "P:b c"], 1)).toBe("a\n\n**b** c\n");
    // An island has no text of its own: the caret's text node says which side of it.
    expect(await split("a `code` b\n", "a  b", "a ", ["P:a ", "P:b"], 1)).toBe("a `code`\n\nb\n");
    expect(await split("a `code` b\n", "a  b", "a ", ["P:a", "P: b"], 0)).toBe("a\n\n`code` b\n");
  });

  it("keeps what follows the cut text: a line that would start another block is escaped", async () => {
    expect(await split("Hello # world\n", "Hello # world", "Hello", ["P:Hello", "P:# world"])).toBe("Hello\n\n\\# world\n");
    expect(await split("a - b\n", "a - b", "a", ["P:a", "P:- b"])).toBe("a\n\n\\- b\n");
    expect(await split("Step 1. go\n", "Step 1. go", "Step", ["P:Step", "P:1. go"])).toBe("Step\n\n1\\. go\n");
    expect(await split("a > b\n", "a > b", "a", ["P:a", "P:> b"])).toBe("a\n\n\\> b\n");
  });

  it("makes a paragraph of the text after the caret in a heading", async () => {
    expect(await split("## Title rest\n\nBody\n", "Title rest", "Title", ["H2:Title", "P:rest", "P:Body"])).toBe("## Title\n\nrest\n\nBody\n");
    expect(await split("# A **b c**\n", "A b c", "A b", ["H1:A b", "P:c"])).toBe("# A **b**\n\n**c**\n");
  });

  it("puts a blank line after the paragraph when the line after the heading has text", async () => {
    for (const mark of ["#", "##", "###", "####", "#####", "######"]) {
      expect(await split(`${mark} Title rest\nBody\n`, "Title rest", "Title", [`H${mark.length}:Title`, "P:rest", "P:Body"]))
        .toBe(`${mark} Title\n\nrest\n\nBody\n`);
    }
    const under = async (below: string, expected: string[]) => {
      for (const eol of ["\n", "\r\n", "\r"]) {
        const source = `# Title rest\n${below}`.replaceAll("\n", eol);
        expect(await split(source, "Title rest", "Title", ["H1:Title", "P:rest", ...expected]))
          .toBe(`# Title\n\nrest\n\n${below}`.replaceAll("\n", eol));
      }
    };
    await under("Next\n====\n", ["H1:Next"]);
    await under("Next\n----\n", ["H2:Next"]);
    await under("---\n", []);
    await under("2. two\n", ["LI:two"]);
    await under("    code\n", []);
    await under("[x]: y\nBody\n", ["P:Body"]);
    await under("| a |\n|---|\n| b |\n", ["TH:a", "TD:b"]);
  });

  it("puts the blank line in the block quote the heading is in", async () => {
    expect(await split("> # Title rest\n> Body\n", "Title rest", "Title", ["H1:Title", "P:rest", "P:Body"]))
      .toBe("> # Title\n>\n> rest\n>\n> Body\n");
    // Without it, the line after the quote would go on with the paragraph in the quote.
    expect(await split("> # Title rest\nBody\n", "Title rest", "Title", ["H1:Title", "P:rest", "P:Body"]))
      .toBe("> # Title\n>\n> rest\n>\nBody\n");
  });

  it("adds no blank line where there is one, or nothing follows the heading", async () => {
    expect(await split("# Title rest", "Title rest", "Title", ["H1:Title", "P:rest"])).toBe("# Title\n\nrest");
    expect(await split("# Title rest\n", "Title rest", "Title", ["H1:Title", "P:rest"])).toBe("# Title\n\nrest\n");
    expect(await split("> # Title rest\n>\n> Body\n", "Title rest", "Title", ["H1:Title", "P:rest", "P:Body"]))
      .toBe("> # Title\n>\n> rest\n>\n> Body\n");
  });

  it("makes a new item of the text after the caret in a list item", async () => {
    expect(await split("- one two\n- three\n", "one two", "one", ["LI:one", "LI:two", "LI:three"])).toBe("- one\n- two\n- three\n");
    expect(await split("- [x] done more\n", "done more", "done", ["LI:done", "LI:more"])).toBe("- [x] done\n- [ ] more\n");
    expect(await split("- one two\n\n- three\n", "one two", "one", ["P:one", "P:two", "P:three"])).toBe("- one\n\n- two\n\n- three\n");
    expect(await split("- a\n  - b c\n", "b c", "b", ["LI:a", "LI:b", "LI:c"])).toBe("- a\n  - b\n  - c\n");
    expect(await split("> - one two\n", "one two", "one", ["LI:one", "LI:two"])).toBe("> - one\n> - two\n");
    expect(await split("* one two\n", "one two", "one", ["LI:one", "LI:two"])).toBe("* one\n* two\n");
  });

  it("numbers the items after a new one, as the editor does", async () => {
    expect(await split("1. one two\n2. three\n3. four\n", "one two", "one", ["LI:one", "LI:two", "LI:three", "LI:four"]))
      .toBe("1. one\n2. two\n3. three\n4. four\n");
    expect(await split("9) a b\n10) c\n", "a b", "a", ["LI:a", "LI:b", "LI:c"])).toBe("9) a\n10) b\n11) c\n");
  });

  it("splits a soft-wrapped item where its lines wrap", async () => {
    expect(await split("- foo\n  bar baz\n", "foo\nbar baz", "foo\nbar", ["LI:foo\nbar", "LI:baz"])).toBe("- foo\n  bar\n- baz\n");
    expect(await split("- foo\n  bar baz\n", "foo\nbar baz", "foo\n", ["LI:foo", "LI:bar baz"])).toBe("- foo\n- bar baz\n");
    expect(await split("- foo\n  bar baz\n", "foo\nbar baz", "foo", ["LI:foo", "LI:bar baz"])).toBe("- foo\n- bar baz\n");
  });

  it("refuses what it cannot split", async () => {
    const refused = async (source: string, text: string, caret: number) => {
      const { model } = await block(source, text);
      expect(planReturn(model, caret)).toMatchObject({ kind: "rejected" });
    };
    await refused("| a b |\n|---|\n| c d |\n", "c d", 1);
    await refused("Title here\n==========\n", "Title here", 5);
    await refused("# Title here #\n", "Title here", 5);
    await refused("- a b\n  - nested\n", "a b", 1);
    await refused("- a b\n\n  second paragraph\n", "a b", 1);
    await refused("- a\n\n  # Title here\n  Body\n", "Title here", 5);
  });
});

describe("Return at the end of a block", () => {
  it("writes nothing, and the first text of the new block writes it", async () => {
    const source = "Hello\n\nTail\n";
    const pending = await pendingAfter(source, "Hello");
    expect(pending).toMatchObject({ at: 5, lead: "\n\n", kind: "paragraph", loose: false });
    const plan = planFill(pending, "x");
    expect(plan).toMatchObject({ kind: "edit", offset: 5, length: 0, replacement: "\n\nx", caret: 1 });
    expect(await expectShows(source, plan, ["P:Hello", "P:x", "P:Tail"])).toBe("Hello\n\nx\n\nTail\n");
    await expectShows(source, planFill(pending, "臺北"), ["P:Hello", "P:臺北", "P:Tail"]);
  });

  it("escapes a first text that would start another block", async () => {
    const source = "Hello\n";
    const pending = await pendingAfter(source, "Hello");
    for (const [typed, written] of [["#", "\\#"], ["-", "\\-"], [">", "\\>"], ["1.", "1\\."], ["*a*", "\\*a*"], ["---", "\\---"]]) {
      const plan = planFill(pending, typed);
      expect(plan, typed).toMatchObject({ kind: "edit", replacement: `\n\n${written}` });
      await expectShows(source, plan, ["P:Hello", `P:${typed}`]);
    }
    expect(planFill(pending, "")).toMatchObject({ kind: "rejected" });
    expect(planFill(pending, "a\nb")).toMatchObject({ kind: "rejected" });
  });

  it("uses the document's line ending", async () => {
    const source = "Hello\r\n\r\n- one\r\n- two\r\n";
    expect(await expectShows(source, planFill(await pendingAfter(source, "Hello"), "x"), ["P:Hello", "P:x", "LI:one", "LI:two"]))
      .toBe("Hello\r\n\r\nx\r\n\r\n- one\r\n- two\r\n");
    expect(await expectShows(source, planFill(await pendingAfter(source, "one"), "x"), ["P:Hello", "LI:one", "LI:x", "LI:two"]))
      .toBe("Hello\r\n\r\n- one\r\n- x\r\n- two\r\n");
    const { model } = await block(source, "Hello");
    expect(await expectShows(source, planBreak(model, 5, undefined, "x"), ["P:Hellox", "LI:one", "LI:two"]))
      .toBe("Hello\\\r\nx\r\n\r\n- one\r\n- two\r\n");
  });

  it("starts a paragraph after a heading and inside a block quote", async () => {
    const heading = "# Title\n\nBody\n";
    await expectShows(heading, planFill(await pendingAfter(heading, "Title"), "x"), ["H1:Title", "P:x", "P:Body"]);
    const quote = "> a\n\nTail\n";
    const plan = planFill(await pendingAfter(quote, "a"), "x");
    expect(await expectShows(quote, plan, ["P:a", "P:x", "P:Tail"])).toBe("> a\n>\n> x\n\nTail\n");
  });

  it("puts a blank line after the paragraph when the line after the heading or list has text", async () => {
    const heading = "# Title\nBody\n";
    expect(await expectShows(heading, planFill(await pendingAfter(heading, "Title"), "x"), ["H1:Title", "P:x", "P:Body"]))
      .toBe("# Title\n\nx\n\nBody\n");
    const quote = "> # Title\r\nBody\r\n";
    expect(await expectShows(quote, planFill(await pendingAfter(quote, "Title"), "x"), ["H1:Title", "P:x", "P:Body"]))
      .toBe("> # Title\r\n>\r\n> x\r\n>\r\nBody\r\n");
    // Dashes right under the paragraph would make it a heading.
    const list = "- one\n---\n";
    expect(await expectShows(list, planFill((await pendingAfter(list, "one")).leaving!, "x"), ["LI:one", "P:x"]))
      .toBe("- one\n\nx\n\n---\n");
  });

  it("starts a list item after a list item", async () => {
    const source = "- one\n- two\n";
    const pending = await pendingAfter(source, "one");
    expect(pending).toMatchObject({ lead: "\n- ", kind: "item", loose: false });
    expect(pending.leaving).toBeUndefined();
    expect(await expectShows(source, planFill(pending, "x"), ["LI:one", "LI:x", "LI:two"])).toBe("- one\n- x\n- two\n");

    const ordered = "1. a\n2. b\n";
    expect(await expectShows(ordered, planFill(await pendingAfter(ordered, "a"), "x"), ["LI:a", "LI:x", "LI:b"])).toBe("1. a\n2. x\n3. b\n");
    const task = "- [x] done\n";
    expect(await expectShows(task, planFill(await pendingAfter(task, "done"), "x"), ["LI:done", "LI:x"])).toBe("- [x] done\n- [ ] x\n");
    const loose = "- one\n\n- two\n";
    const item = await pendingAfter(loose, "two");
    expect(item.loose).toBe(true);
    expect(await expectShows(loose, planFill(item, "x"), ["P:one", "P:two", "P:x"])).toBe("- one\n\n- two\n\n- x\n");
  });

  it("leaves the list from an empty item at its end", async () => {
    const source = "- one\n- two\n\nTail\n";
    const pending = await pendingAfter(source, "two");
    expect(pending.leaving).toMatchObject({ lead: "\n\n", kind: "paragraph" });
    expect(await expectShows(source, planFill(pending.leaving!, "x"), ["LI:one", "LI:two", "P:x", "P:Tail"])).toBe("- one\n- two\n\nx\n\nTail\n");
    const quoted = "> - one\n";
    const leaving = (await pendingAfter(quoted, "one")).leaving!;
    expect(await expectShows(quoted, planFill(leaving, "x"), ["LI:one", "P:x"])).toBe("> - one\n>\n> x\n");
  });
});

describe("Return at the start of a block", () => {
  it("writes nothing, and the first text of the new block writes it before the block", async () => {
    const source = "Hello\n\nTail\n";
    const pending = await pendingBefore(source, "Tail");
    expect(pending).toMatchObject({ at: 7, lead: "", trail: "\n\n", kind: "paragraph", loose: false });
    const plan = planFill(pending, "x");
    expect(plan).toMatchObject({ kind: "edit", offset: 7, length: 0, replacement: "x\n\n", caret: 1 });
    expect(await expectShows(source, plan, ["P:Hello", "P:x", "P:Tail"])).toBe("Hello\n\nx\n\nTail\n");
    expect(await expectShows(source, planFill(await pendingBefore(source, "Hello"), "#"), ["P:#", "P:Hello", "P:Tail"]))
      .toBe("\\#\n\nHello\n\nTail\n");
  });

  it("uses the document's line ending", async () => {
    const source = "Hello\r\n\r\nTail\r\n";
    expect(await expectShows(source, planFill(await pendingBefore(source, "Tail"), "x"), ["P:Hello", "P:x", "P:Tail"]))
      .toBe("Hello\r\n\r\nx\r\n\r\nTail\r\n");
  });

  it("starts a paragraph before a heading and inside a block quote", async () => {
    const heading = "Intro\n\n# Title\n";
    expect(await expectShows(heading, planFill(await pendingBefore(heading, "Title"), "x"), ["P:Intro", "P:x", "H1:Title"]))
      .toBe("Intro\n\nx\n\n# Title\n");
    const quote = "> a\n\nTail\n";
    expect(await expectShows(quote, planFill(await pendingBefore(quote, "a"), "x"), ["P:x", "P:a", "P:Tail"])).toBe("> x\n>\n> a\n\nTail\n");
  });

  it("puts a blank line before the new paragraph after a paragraph's line", async () => {
    const source = "Text\n# Title\n";
    expect(await expectShows(source, planFill(await pendingBefore(source, "Title"), "x"), ["P:Text", "P:x", "H1:Title"]))
      .toBe("Text\n\nx\n\n# Title\n");
    // The block's own scope runs back to a blank line, so it has that line too.
    const { model } = await block(source, "Title");
    const plan = planReturn(model, 0);
    if (plan.kind !== "pending") throw new Error(`not pending: ${JSON.stringify(plan)}`);
    expect(applied(source, planFill(plan.block, "x") as Edit)).toBe("Text\n\nx\n\n# Title\n");
  });

  it("starts a list item before a list item and numbers the items on", async () => {
    const source = "- one\n- two\n";
    const pending = await pendingBefore(source, "two");
    expect(pending).toMatchObject({ lead: "- ", trail: "\n", kind: "item", loose: false });
    expect(await expectShows(source, planFill(pending, "x"), ["LI:one", "LI:x", "LI:two"])).toBe("- one\n- x\n- two\n");
    expect(await expectShows(source, planFill(await pendingBefore(source, "one"), "x"), ["LI:x", "LI:one", "LI:two"]))
      .toBe("- x\n- one\n- two\n");

    const ordered = "1. a\n2. b\n";
    expect(await expectShows(ordered, planFill(await pendingBefore(ordered, "a"), "x"), ["LI:x", "LI:a", "LI:b"])).toBe("1. x\n2. a\n3. b\n");
    const task = "- [x] done\n";
    expect(await expectShows(task, planFill(await pendingBefore(task, "done"), "x"), ["LI:x", "LI:done"])).toBe("- [ ] x\n- [x] done\n");
    const loose = "- one\n\n- two\n";
    const item = await pendingBefore(loose, "two");
    expect(item.loose).toBe(true);
    expect(await expectShows(loose, planFill(item, "x"), ["P:one", "P:x", "P:two"])).toBe("- one\n\n- x\n\n- two\n");
    const nested = "> - a\n>   - b\n";
    expect(await expectShows(nested, planFill(await pendingBefore(nested, "b"), "x"), ["LI:a", "LI:x", "LI:b"]))
      .toBe("> - a\n>   - x\n>   - b\n");
  });
});

describe("Return in MDX", () => {
  it("splits a paragraph inside a flow component and escapes what MDX would read", async () => {
    const source = "<Note>\n\nHello world\n\n</Note>\n";
    const { model } = await block(source, "Hello world", 0, "mdx");
    const plan = planReturn(model, 5);
    expect(await expectShows(source, plan, ["P:Hello", "P:world"], "mdx")).toBe("<Note>\n\nHello\n\nworld\n\n</Note>\n");

    const plain = "Hello\n";
    const end = await block(plain, "Hello", 0, "mdx");
    const pending = planReturn(end.model, 5);
    if (pending.kind !== "pending") throw new Error("not pending");
    for (const [typed, written] of [["{", "\\{"], ["<", "\\<"]]) {
      const filled = planFill(pending.block, typed);
      expect(filled).toMatchObject({ kind: "edit", replacement: `\n\n${written}` });
      await expectShows(plain, filled, ["P:Hello", `P:${typed}`], "mdx");
    }
  });
});

describe("Shift-Return", () => {
  async function broken(source: string, text: string, before: string, expected: string[], typed = ""): Promise<string> {
    const { key, model } = await block(source, text);
    const plan = planBreak(model, before.length, undefined, typed);
    expect(plan.kind).toBe("edit");
    const edited = await expectShows(source, plan, expected);
    const element = blockForKey(await preview("md", edited), key)!;
    expect(element.querySelectorAll("br")).toHaveLength(1);
    return edited;
  }

  it("writes a backslash before the line ending, and the line's prefix after it", async () => {
    expect(await broken("Hello world\n", "Hello world", "Hello", ["P:Helloworld"])).toBe("Hello\\\nworld\n");
    expect(await broken("- Hello world\n", "Hello world", "Hello ", ["LI:Helloworld"])).toBe("- Hello\\\n  world\n");
    expect(await broken("> a b\n", "a b", "a", ["P:ab"])).toBe("> a\\\n> b\n");
    expect(await broken("a **b c** d\n", "a b c d", "a b", ["P:a bc d"])).toBe("a **b\\\nc** d\n");
    expect(await broken("one # two\n", "one # two", "one", ["P:one# two"])).toBe("one\\\n\\# two\n");
  });

  it("puts the caret in the text after the break", async () => {
    const { model } = await block("Hello world\n", "Hello world");
    const plan = planBreak(model, 5);
    expect(plan).toMatchObject({ kind: "edit", caret: 5, preferredRun: 1 });
  });

  it("is planned at the end of a block with the text typed after it", async () => {
    expect(await broken("Hello\n", "Hello", "Hello", ["P:Hellox"], "x")).toBe("Hello\\\nx\n");
    expect(await broken("Hello\n", "Hello", "Hello", ["P:Hello#"], "#")).toBe("Hello\\\n\\#\n");
    expect(await broken("Hello\n", "Hello", "Hello", ["P:Hello---"], "---")).toBe("Hello\\\n\\---\n");
    const { model } = await block("Hello\n", "Hello");
    expect(planBreak(model, 5)).toMatchObject({ kind: "rejected" });
    expect(planBreak(model, 2, undefined, "x")).toMatchObject({ kind: "rejected" });
    expect(planBreak(model, 5, undefined, "x")).toMatchObject({ kind: "edit", caret: 6 });
  });

  it("is refused where a line cannot be broken", async () => {
    const heading = await block("# Title here\n", "Title here");
    expect(planBreak(heading.model, 5)).toMatchObject({ kind: "rejected" });
    const cell = await block("| a b |\n|---|\n| c d |\n", "c d");
    expect(planBreak(cell.model, 1)).toMatchObject({ kind: "rejected" });
  });
});

describe("Backspace at the start of a paragraph", () => {
  async function joined(source: string, text: string, expected: string[], caret: number): Promise<string> {
    const { key, model } = await block(source, text, 1);
    const plan = planJoin(model.scope, key);
    expect(plan).toMatchObject({ kind: "edit", caret });
    return expectShows(source, plan, expected);
  }

  it("joins it to the paragraph or heading before it", async () => {
    expect(await joined("A\n\nB\n\nC\n", "B", ["P:AB", "P:C"], 1)).toBe("AB\n\nC\n");
    expect(await joined("# Title\n\nrest\n", "rest", ["H1:Titlerest"], 5)).toBe("# Titlerest\n");
    expect(await joined("# Title #\n\nrest\n", "rest", ["H1:Titlerest"], 5)).toBe("# Titlerest\n");
    expect(await joined("> a\n>\n> b\n", "b", ["P:ab"], 1)).toBe("> ab\n");
    expect(await joined("a **b**\n\n*c* d\n", "c d", ["P:a bc d"], 3)).toBe("a **b***c* d\n");
  });

  it("is the inverse of Return", async () => {
    const source = "Hello world\n\nTail\n";
    const edited = await split(source, "Hello world", "Hello", ["P:Hello", "P:world", "P:Tail"]);
    expect(await joined(edited, "world", ["P:Helloworld", "P:Tail"], 5)).toBe("Helloworld\n\nTail\n");
  });

  it("escapes what the seam would turn into formatting", async () => {
    expect(await joined("a*\n\nb*c\n", "b*c", ["P:a*b*c"], 2)).toBe("a\\*b*c\n");
  });

  it("joins after a soft line break with CR LF or CR line endings", async () => {
    expect(await joined("a\nb\n\nc\n", "c", ["P:a\nbc"], 3)).toBe("a\nbc\n");
    expect(await joined("a\r\nb\r\n\r\nc\r\n", "c", ["P:a\nbc"], 3)).toBe("a\r\nbc\r\n");
    expect(await joined("a\rb\r\rc\r", "c", ["P:a\nbc"], 3)).toBe("a\rbc\r");
  });

  it("is refused when the block before is neither", async () => {
    const refused = async (source: string, text: string) => {
      const { key, model } = await block(source, text, 1);
      expect(planJoin(model.scope, key)).toMatchObject({ kind: "rejected" });
    };
    await refused("First\n\nSecond\n", "First");
    await refused("- item\n\nPara\n", "Para");
    await refused("```\ncode\n```\n\nPara\n", "Para");
    await refused("- a\n- b\n", "b");
    await refused("A\n\n# B\n", "B");
  });
});

describe("a block left without text", () => {
  async function removed(source: string, text: string, expected: string[]): Promise<{ edited: string; pending: PendingBlock }> {
    const { key, model } = await block(source, text, 1);
    const plan = planRemove(model.scope, key, text);
    if (plan.kind !== "removed") throw new Error(`not removed: ${JSON.stringify(plan)}`);
    return { edited: await expectShows(source, plan, expected), pending: plan.block };
  }

  /** The pending block's scope is of the document after the removal. */
  async function refilled(edited: string, pending: PendingBlock, expected: string[]): Promise<string> {
    return expectShows(edited, planFill(pending, "x"), expected);
  }

  it("goes from the source when it is a paragraph, and its next text writes it back", async () => {
    const paragraph = await removed("A\n\nB\n\nC\n", "B", ["P:A", "P:C"]);
    expect(paragraph.edited).toBe("A\n\nC\n");
    expect(paragraph.pending).toMatchObject({ at: 1, lead: "\n\n", trail: "" });
    expect(paragraph.pending.marker).toBeUndefined();
    expect(await refilled(paragraph.edited, paragraph.pending, ["P:A", "P:x", "P:C"])).toBe("A\n\nx\n\nC\n");
    expect(planDrop(paragraph.pending)).toMatchObject({ kind: "rejected" });

    const quoted = await removed("> a\n>\n> b\n", "b", ["P:a"]);
    expect(quoted.edited).toBe("> a\n");
    expect(await refilled(quoted.edited, quoted.pending, ["P:a", "P:x"])).toBe("> a\n>\n> x\n");

    // With nothing before it, it is written back before what follows it.
    const first = await removed("First\n\nSecond\n", "First", ["P:Second"]);
    expect(first.edited).toBe("Second\n");
    expect(await refilled(first.edited, first.pending, ["P:x", "P:Second"])).toBe("x\n\nSecond\n");

    const only = await removed("Hello\n", "Hello", []);
    expect(only.edited).toBe("\n");
    expect(await refilled(only.edited, only.pending, ["P:x"])).toBe("x\n");
  });

  it("keeps the marker of a list item or heading, which Backspace then removes", async () => {
    const item = await removed("- a\n- b\n- c\n", "b", ["LI:a", "LI:c"]);
    expect(item.edited).toBe("- a\n- \n- c\n");
    expect(item.pending).toMatchObject({ lead: "", trail: "", marker: { tag: "li", line: 2, ordinal: 0 }, kind: "item" });
    expect(await refilled(item.edited, item.pending, ["LI:a", "LI:x", "LI:c"])).toBe("- a\n- x\n- c\n");
    expect(await expectShows(item.edited, planDrop(item.pending), ["LI:a", "LI:c"])).toBe("- a\n- c\n");

    const heading = await removed("A\n\n## H\n\nC\n", "H", ["P:A", "P:C"]);
    expect(heading.edited).toBe("A\n\n## \n\nC\n");
    expect(await refilled(heading.edited, heading.pending, ["P:A", "H2:x", "P:C"])).toBe("A\n\n## x\n\nC\n");
    expect(await expectShows(heading.edited, planDrop(heading.pending), ["P:A", "P:C"])).toBe("A\n\nC\n");

    const title = await removed("# T\n\nBody\n", "T", ["P:Body"]);
    expect(await refilled(title.edited, title.pending, ["H1:x", "P:Body"])).toBe("# x\n\nBody\n");
    expect(await expectShows(title.edited, planDrop(title.pending), ["P:Body"])).toBe("Body\n");

    const sole = await removed("- only\n", "only", []);
    expect(sole.edited).toBe("- \n");
    expect(await refilled(sole.edited, sole.pending, ["LI:x"])).toBe("- x\n");
    // Nothing is beside it to say where the list was.
    expect(planDrop(sole.pending)).toMatchObject({ kind: "rejected" });

    const inQuote = await removed("> only\n\nTail\n", "only", ["P:Tail"]);
    expect(inQuote.edited).toBe("> \n\nTail\n");
    expect(await refilled(inQuote.edited, inQuote.pending, ["P:x", "P:Tail"])).toBe("> x\n\nTail\n");
  });

  it("goes whole where its marker cannot stay without text", async () => {
    // A task item's box is text unless something follows it.
    const task = await removed("- [x] a\n- [ ] b\n", "b", ["LI:a"]);
    expect(task.edited).toBe("- [x] a\n");
    expect(task.pending).toMatchObject({ lead: "\n- [ ] ", kind: "item" });
    expect(task.pending.marker).toBeUndefined();
    expect(await refilled(task.edited, task.pending, ["LI:a", "LI:x"])).toBe("- [x] a\n- [ ] x\n");
    // An empty item cannot start a list right under a paragraph.
    const nested = await removed("- parent\n  - one\n  - two\n", "one", ["LI:parent", "LI:two"]);
    expect(nested.edited).toBe("- parent\n  - two\n");
    expect(await refilled(nested.edited, nested.pending, ["LI:parent", "LI:x", "LI:two"])).toBe("- parent\n  - x\n  - two\n");
  });

  it("stays when removing it would change what is around it", async () => {
    const refused = async (source: string, text: string) => {
      const { key, model } = await block(source, text, 1);
      expect(planRemove(model.scope, key, text)).toMatchObject({ kind: "rejected" });
    };
    // Two lists that would become one.
    await refused("- a\n\nP\n\n- b\n", "P");
    await refused("| a |\n|---|\n| c |\n", "c");
  });

  it("stays when the source has more text there than the page shows", async () => {
    const { key, model } = await block("One\n\nTwo\nThree\n", "Two\nThree", 1);
    expect(planRemove(model.scope, key, "Two")).toMatchObject({ kind: "rejected" });
    expect(planRemove(model.scope, key, "Two\nThree")).toMatchObject({ kind: "removed" });
  });
});
