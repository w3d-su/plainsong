// Use the preview's installed parsers in pipeline.ts order. Parse only, so neither
// MDX evaluation nor HTML rendering is needed to inspect authored syntax.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";

const preview = createRequire(new URL("../../preview-src/package.json", import.meta.url));
const { unified } = await import(preview.resolve("unified"));
const plugin = async (name) => (await import(preview.resolve(name))).default;
const parse = await plugin("remark-parse");
const mdx = await plugin("remark-mdx");
const gfm = await plugin("remark-gfm");
const math = await plugin("remark-math");
const markdownParser = unified().use(parse).use(gfm).use(math);
const mdxParser = unified().use(parse).use(mdx).use(gfm).use(math);

const [, , executable, seedArg = "358", countArg = "500"] = process.argv;
const seed = Number(seedArg);
const count = Number(countArg);
assert(Number.isSafeInteger(seed) && seed >= 0 && seed <= 0xffffffff, "Expected a uint32 seed");
assert(Number.isSafeInteger(count) && count >= 0, "Expected a nonnegative document count");
let state = seed;
function pick(values) {
  state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
  return values[Math.floor((state / 2 ** 32) * values.length)];
}

const markdown = [
  "[a\nb]: /url\nparagraph\n\n[a b]",
  '[a](/x "t)\nu")',
  'text <span title=">\nabc">next</span>',
  "[a](foo `code)\nbar` baz)",
  '[a](foo [b](/x "t))\nu")',
  "a <b `code>\nmore`",
  "a </b `code>\nmore`",
  "a <!--> `code -->\nmore`",
  "a <!---> `code -->\nmore`",
  "a | b |\n--- | --- | ---",
  "a | b | \\\n--- | ---\nc | d",
  "a\n01. b\nc",
  "a\n01) b\nc",
  "a  \\\nb",
  "a\\  \\\nb",
  "*a [b*](/u)\n[d*]",
  "[outer *start [inner](/v)](/u)\nend*",
  "[outer *start ![inner](/v)](/u)\nend*",
  "[outer [inner](/v)](foo`a\nb`)",
  "Read [see [^1](note) and\ncontinue](/guide)\n\n[^1]: Background",
  "Read [^n](foo`one)\ntwo`\n\n[^n]: Note",
  'Read [^1](/guide "one\ntwo")',
  "- [x]\n  finish",
  "- [ ]\n  finish",
  "- [x] finish\n  today",
  "- [x]\\\n  text",
  "see https://example.com/`path\ntext `code\nmore`",
  "see www.example.com/$path\ntext $math\nmore$",
  "first\t  \nsecond",
  "first  \t  \nsecond",
  "first  \t\nsecond",
];
const expressions = [
  "export const small = width < 640\n\none\ntwo",
  "export const small = width <\n\n  640\n  && ready",
  'export const load = () => import("./example.js")\n\none\ntwo',
  "export const url = import.meta.url\n\none\ntwo",
  'a {typeof /[}]/.exec(value)\n || "fallback"} b',
  'export const items = [\n  "a",\n\n  "b",\n  "c"\n]',
  "export const x = (\n  1\n\n  + 2\n  + 3\n)",
  "export const x =\n\n  a\n  + b",
  "export const f = x =>\n\n  x\n  + 1",
  "export const x\n\n  = a\n  + b",
  "export const x = flag ? { foo: 1 }\n\n  : b\n  + c",
  "import {x}\n\nfrom\n'a'",
  "export function f()\n\n{\n  return 2\n}",
  "export const x = a,\n\n y = b\n + c",
  "export const x = a &&\n\n b\n || c",
  "export const x = a ?\n b :\n\n c\n + d",
  'text {/[}]/.test(value)\n? "yes" : "no"} done',
  'text {(() => { return /}/ })()\n? "yes" : "no"} done',
  "text {(() => { if (a) /}/.test(x) })()\n&& 1} done",
  "text {x++ / f({ a: 1 / 2 })\n&& 1} done",
  "text {x-- / f({ a: 1 / 2 })\n&& 1} done",
  "text {`a ${`}`}`\n&& 1} done",
  'text {<Box title="a\n}" />\n&& 1} done',
  '{\n"a \\\n}"\n+ b\n}',
  "{x // }\n+ y} text\nnext",
  "{/*\n".repeat(64) + "*/ 1} prose",
  '<Box title="\n' + "<X\n".repeat(64) + '" />',
];
const endings = ["\n", "\r", "\r\n"];
const prose = [
  "中文段落", "text", "`code`", "$x+y$", "[link](/url)", "**strong**", "~~del~~",
  "a b", "one | two", "www.example.org", "`a\nb`", "*a\nb*", "[a](/b 'c\nd')",
];
function paragraph() {
  const prefix = pick(["", "", "> "]);
  const lines = Array.from({ length: pick([2, 3, 5, 8]) }, () => pick(prose) + pick(["", "", " ", "  ", "\\", "  \\"]));
  return lines.join("\n").split("\n").map((line) => prefix + line).join("\n");
}

function* documents() {
  for (const [isMDX, cases] of [[false, markdown], [true, expressions]]) {
    for (const example of cases) {
      for (const ending of endings) yield { mdx: isMDX, source: example.replaceAll("\n", ending) };
    }
  }
  for (let index = 0; index < count; index++) {
    const isMDX = pick([true, false]);
    const example = pick(isMDX ? expressions : markdown);
    const blocks = [paragraph(), example, paragraph()];
    yield { mdx: isMDX, source: blocks.join("\n\n").replaceAll("\n", pick(endings)) };
  }
}

// Build the expected mdast from the original. Only edited soft breaks in text
// or edited hard break nodes may change. Retain all other values, including
// raw code, HTML, URLs, titles, MDX source, and unconverted breaks.
function expectedTree(tree, source, { operation, offsets }) {
  const lines = source.split(/\r\n?|\n/);
  const split = operation === "softToParagraphs";
  const targets = new Set(offsets.map((offset) =>
    source.slice(0, offset).split(/\r\n?|\n/).length - Number(split)
  ));
  assert.equal(targets.size, offsets.length);
  const boundary = Symbol("paragraph boundary");
  function visit(node) {
    if (node.type === "break" && operation === "hardToSoft" && targets.delete(node.position.start.line)) {
      const ending = source.slice(node.position.start.offset, node.position.end.offset).match(/\r\n?|\n/)[0];
      return [{ type: "text", value: ending, softened: true }];
    }
    if (node.type === "text" && operation !== "hardToSoft") {
      const parts = node.value.split(/(\r\n?|\n)/);
      let line = node.position.start.line;
      return parts.flatMap((value, index) => {
        if (index % 2 && targets.delete(line++)) {
          if (split) return boundary;
          // The backslash makes any trailing whitespace part of the preceding text.
          const spaces = lines[line - 2].match(/[ \t]*$/)[0];
          return [{ type: "text", value: spaces }, { type: "break" }];
        }
        return { type: "text", value };
      });
    }
    if (!node.children) return [node];
    const groups = [[]];
    for (const child of node.children.flatMap(visit)) {
      const group = groups.at(-1);
      if (child === boundary) {
        assert.equal(node.type, "paragraph", "Split inside inline syntax");
        groups.push([]);
      } else if (child.type === "text" && group.at(-1)?.type === "text") {
        if (child.softened) group.at(-1).value = group.at(-1).value.replace(/[ \t]+$/, "");
        group.at(-1).value += child.value;
      } else if (child.type !== "text" || child.value) {
        group.push({ ...child });
      }
    }
    // Splitting a direct paragraph child adds a blank line inside this item.
    if (node.type === "listItem" && groups[0].length > node.children.length) {
      return [{ ...node, spread: true, children: groups[0] }];
    }
    return groups.map((children) => ({ ...node, children }));
  }
  const [result] = visit(tree);
  assert.equal(targets.size, 0, "Edited a line ending outside the requested break kind");
  return result;
}

function comparable(tree) {
  // Ignore source coordinates and duplicate Acorn metadata.
  return JSON.parse(JSON.stringify(tree, (key, value) => {
    if (key === "position" || key === "estree" || key === "softened") return undefined;
    return value;
  }));
}

const inputs = [...documents()];
const output = execFileSync(executable, {
  input: inputs.map((doc) => JSON.stringify(doc)).join("\n") + "\n",
  encoding: "utf8",
  maxBuffer: 128 * 1024 * 1024,
}).trimEnd().split("\n");
assert.equal(output.length, inputs.length);
const edits = { softToHard: 0, hardToSoft: 0, softToParagraphs: 0 };
for (const [index, input] of inputs.entries()) {
  const parser = input.mdx ? mdxParser : markdownParser;
  const results = JSON.parse(output[index]);
  assert.equal(results.length, 3);
  for (const result of results) {
    try {
      const expected = expectedTree(parser.parse(input.source), input.source, result);
      const actual = parser.parse(result.converted);
      assert.deepEqual(comparable(actual), comparable(expected));
      assert(result.idempotent, "Conversion changed the document again on a second pass");
      edits[result.operation] += result.offsets.length;
    } catch (error) {
      console.error(JSON.stringify({ seed, index, ...input, ...result }));
      throw error;
    }
  }
}
console.log({ seed, documents: inputs.length, comparisons: inputs.length * 3, edits });
